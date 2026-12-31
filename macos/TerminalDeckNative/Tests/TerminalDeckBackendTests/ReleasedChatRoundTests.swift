import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// 26 Dec 2026: the end of every chat round (every 37 s) compared every file with every relationship and read everything
/// again, 5 to 18 processor seconds with nothing changed. The links are laid out by path, and the full pass needs a reason.
@Suite("Released chats: a quiet round costs nothing", .serialized)
struct ReleasedChatRoundTests {
  final class Held<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock(); private var held: T
    init(_ value: T) { held = value }
    var value: T { get { lock.withLock { held } } set { lock.withLock { held = newValue } } }
  }
  actor Outbox: CloudOutboxPort {
    private(set) var sent: [CloudOperation] = []
    private var owners: [String: any CloudDomainAdapter] = [:]
    private var queued: Int64 = 0
    func setQueued(_ value: Int64) { queued = value }
    func owner(_ domain: String) -> (any CloudDomainAdapter)? { owners[domain] }
    func register(adapter: any CloudDomainAdapter) async throws {
      for kind in (adapter as? any CloudDomainDeclaring)?.declaredDomains ?? [] { owners[kind] = adapter }
    }
    func firstRead(owner: String, domains: Set<String>) async throws {}
    func queuedBytes(domain: String, stopAfter: Int64) async throws -> Int64? { queued }
    func enqueue(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudLocalReceipt {
      sent += operations
      return .init(operationIds: operations.map(\.opId), queued: operations.count, bytes: 0, savedAt: 1)
    }
    func paths() -> Set<String> { Set(sent.compactMap(\.source.recordId)) }
    func coverage(sourceId: String) async throws -> CloudCoverage { throw CloudFailure.unsupportedFormat }
    func flush() async throws -> [CloudReceipt] { [] }
    func restoreProgress() async throws -> CloudRestoreProgress { throw CloudFailure.unsupportedFormat }
    func contextReady(projectId: String) async throws -> CloudContextReady { throw CloudFailure.unsupportedFormat }
    func bootstrap(_ snapshots: [CloudDomainSnapshot]) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
    func bootstrap(sources: [any CloudDomainAdapter], cut: CloudSnapshotCut) async throws -> CloudCheckpointReceipt { throw CloudFailure.unsupportedFormat }
    func pull() async throws -> [CloudImportReceipt] { [] }
    func setPaused(_ paused: Bool) async throws {}
  }
  struct Content: CloudContentPort {
    func seal(_ bytes: Data, blobId: String, storageClass: CloudStorageClass, purpose: CloudPurpose, epoch: Int,
      codec: CloudContentCodec) async throws -> CloudContentEnvelope { throw CloudFailure.unavailable }
    func open(_ envelope: CloudContentEnvelope) async throws -> Data { throw CloudFailure.unavailable }
    func state(storageClass: CloudStorageClass) async -> CloudContentState { .init(available: false, epoch: 1) }
  }
  static let subject = String(repeating: "a", count: 64)
  static let i20 = CloudBrainFilesFormat.domain("I20")
  static let send: BackendCloudChatsUploader.Send = { _, _, _ in throw CloudFailure.unavailable }

  /// One invented Mac with the real owner, the real file engine and real watchers.
  final class Mac: Sendable {
    let base: URL, data: URL, owner: BackendCloudReleasedChats, outbox = Outbox(), device = UUID().uuidString.lowercased()
    let relations: Held<BackendCloudReleasedChatRelations>
    let mayUpload = Held(true), pictures = Held(false), project = Held<URL?>(nil), cuts = Held(0)
    let now = Held(ContinuousClock.now)
    init(_ base: URL, relations: BackendCloudReleasedChatRelations) throws {
      self.base = base; data = base.appendingPathComponent("data")
      try FileManager.default.createDirectory(at: data.appendingPathComponent("hoot"), withIntermediateDirectories: true)
      self.relations = Held(relations)
      let held = self.relations, mayUpload = mayUpload, pictures = pictures, project = project, cuts = cuts
      owner = try BackendCloudReleasedChats(outbox: outbox, content: Content(), deviceId: device, subjectHash: ReleasedChatRoundTests.subject,
        dataRoot: data, hootRoot: data.appendingPathComponent("hoot"),
        directory: data.appendingPathComponent("cloud/" + ReleasedChatRoundTests.subject + "/released-chats"),
        ports: .init(homes: { [] }, projects: { project.value.map { [.init(projectId: "p", rootId: "root", path: $0)] } ?? [] },
          resolveProject: { _, _ in project.value }, mayUpload: { mayUpload.value },
          chatCut: { cuts.value += 1; return held.value.cut() },
          isListed: { sessions, refs in
            let look = held.value.look
            return !look.refs.isDisjoint(with: refs) || !look.sessions.isDisjoint(with: sessions)
          }, picturesMayUpload: { pictures.value }), rawArchive: false)
    }
    func write(_ path: String, _ text: String) throws {
      let file = data.appendingPathComponent(path)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: file)
    }
    func round() async { await owner.listed(relations.value.rows, relations: relations.value, send: ReleasedChatRoundTests.send) }
    /// The first passes and what the watchers say about files written just before are over.
    func settle() async throws {
      var last = -1
      for _ in 0..<40 {
        await round()
        try await Task.sleep(for: .milliseconds(700))
        let passes = await owner.fullPasses
        if passes == last { return }
        last = passes
      }
    }
    func start() async throws {
      let now = now
      await owner.setClock { now.value }
      try await owner.start(watch: true)
      try await settle()
    }
    /// Full passes that `change` and one round after it cause.
    func passes(_ change: () async throws -> Void = {}) async throws -> Int {
      let before = await owner.fullPasses
      try await change()
      await round()
      return await owner.fullPasses - before
    }
    func close() async { await owner.stop(); try? FileManager.default.removeItem(at: base) }
  }

  /// `sessions` sessions whose sources are `paths` histories; the app chats' folders are the listed ones' `snap`.
  static func relations(data: URL, sessions: Int, paths: Int, apps: Int, binned: Set<String> = [],
    stamp: Double = 1) -> BackendCloudReleasedChatRelations {
    var state = BackendCloudChatsUploader.State()
    for index in 0..<paths {
      let session = "s\(index % sessions)"
      var stream = BackendCloudChatsUploader.Stream()
      stream.source = "/Users/nobody/.claude/projects/-Users-nobody-project-\(index % 40)/chat-\(index)/subagents/agent-\(index)" + (index % 50 == 0 ? ".txt" : ".jsonl")
      stream.length = Int64(stamp)
      state.sessions[session, default: .init()].streams["tool:\(index)"] = stream
    }
    for id in binned { state.sessions[id, default: .init()].binned = true }
    let listed = (0..<apps).map { index in
      BackendCloudChats.Listed(row: .init(sessionId: "s\(index)", name: "Chat", lastUsedAt: Int64(stamp)),
        source: .init(readable: .appChat, snap: data.appendingPathComponent("session-chats/tab-\(index)/chat.json")))
    }
    let rows = (0..<sessions).map { index in
      BackendCloudSessionsRead.Row(ref: "ref-\(index)", name: "Chat", lastUsedAt: stamp, project: .init(cloudRef: "p", name: "P"), ai: "claude",
        machineName: "Mini", machineOn: true, mine: true, sessionId: "s\(index)")
    }
    return .init(rows: rows, listed: listed, state: state)
  }
  static func folder() throws -> URL {
    let base = CloudBrainMemoryFixture.approvedRoot.appendingPathComponent("round-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
  }
  static func mac(apps: Int = 3) async throws -> Mac {
    let base = try folder(), data = base.appendingPathComponent("data")
    let mac = try Mac(base, relations: relations(data: data, sessions: 5, paths: 20, apps: apps))
    for index in 0..<apps { try mac.write("session-chats/tab-\(index)/chat.json", #"{"events":[]}"#) }
    try await mac.start()
    return mac
  }

  // MARK: The links answer exactly as before

  /// The rule as it was written until 26 Dec, one comparison per relationship.
  static func before(_ all: [BackendCloudReleasedChatCut.Relationship], _ path: String) -> [BackendCloudReleasedChatCut.Relationship] {
    all.filter { relation in
      let root = relation.path.standardizedFileURL.path
      return path == root || relation.recursive && path.hasPrefix(root + "/")
    }
  }
  @Test func everyPathGetsTheSameSessionsRefsAndBinAsBefore() {
    var random = SystemRandomNumberGenerator()
    let names = ["a", "b", "ab", "a.jsonl", "a b", "\u{e9}", "e\u{301}", "chat"]
    func path() -> String { "/" + (0..<Int.random(in: 1...5, using: &random)).map { _ in names.randomElement(using: &random)! }.joined(separator: "/") }
    var matched = 0
    for _ in 0..<60 {
      let all = (0..<40).map { _ in
        BackendCloudReleasedChatCut.Relationship(path: URL(fileURLWithPath: path() + (Int.random(in: 0..<6, using: &random) == 0 ? "/../b/./a" : "")),
          recursive: .random(using: &random), session: "s\(Int.random(in: 0..<6, using: &random))",
          ref: Bool.random(using: &random) ? "r\(Int.random(in: 0..<6, using: &random))" : nil, binned: .random(using: &random))
      } + [.init(path: URL(fileURLWithPath: "/"), recursive: true, session: "root", ref: nil, binned: false)]
      let index = BackendCloudReleasedChatCut.Index(all)
      for file in (0..<60).map({ _ in path() }) + ["/"] {
        let old = Self.before(all, file), new = index.owners(of: file)
        #expect(old.isEmpty == (new == nil), "\(file)")
        #expect(new?.sessions ?? [] == Set(old.map(\.session)))
        #expect(new?.refs ?? [] == Set(old.compactMap(\.ref)))
        #expect((new?.binned ?? true) == old.allSatisfy(\.binned))
        if new != nil { matched += 1 }
      }
    }
    #expect(matched > 300)
  }

  @Test func theLookDiffersWhenTheCutWouldAndNotWithEveryMessage() {
    let data = URL(fileURLWithPath: "/data")
    func make(_ sessions: Int = 5, _ paths: Int = 20, _ apps: Int = 2, _ binned: Set<String> = [], _ stamp: Double = 1) -> BackendCloudReleasedChatRelations {
      Self.relations(data: data, sessions: sessions, paths: paths, apps: apps, binned: binned, stamp: stamp)
    }
    let first = make().look
    #expect(make(5, 20, 2, [], 99).look == first, "a later message is not a change")
    #expect(make(6).look != first && make(5, 21).look != first && make(5, 20, 3).look != first && make(5, 20, 2, ["s1"]).look != first)
  }

  @Test func aMissingFileOrListNeverLosesALinkAndTheSavedFileIsOnlyWrittenForAChange() async throws {
    let base = try Self.folder(); defer { try? FileManager.default.removeItem(at: base) }
    let gate = BackendReleasedChatGate(); gate.open()
    let device = UUID().uuidString.lowercased(), root = base.appendingPathComponent("chats")
    let links = BackendCloudReleasedChatLinks(directory: base.appendingPathComponent("links"), device: device, gate: gate, isListed: { _, _ in true })
    let source = BackendCloudBrainFilesSource(sourceId: "session-chats", root: root, include: ["**"], projection: .createOnly(transform: nil))
    try FileManager.default.createDirectory(at: root.appendingPathComponent("tab"), withIntermediateDirectories: true)
    let file = root.appendingPathComponent("tab/chat.json"), out = base.appendingPathComponent("links/links-out/" + device + ".json")
    try Data("{}".utf8).write(to: file)
    func cut(_ binned: Bool) -> BackendCloudReleasedChatCut {
      .init(relationships: [.init(path: root.appendingPathComponent("tab"), recursive: true, session: "s", ref: "r", binned: binned)])
    }
    func number() throws -> Int { try #require(FileManager.default.attributesOfItem(atPath: out.path)[.systemFileNumber] as? Int) }
    try await links.update(cut: cut(false), roots: [], sources: [source])
    let written = try Data(contentsOf: out), first = try number()
    #expect(links.captureAllowed(source: "session-chats", relative: "tab/chat.json"))
    try await links.update(cut: cut(false), roots: [], sources: [source])
    #expect(try number() == first)
    try await links.update(cut: cut(true), roots: [], sources: [source])
    #expect(!links.captureAllowed(source: "session-chats", relative: "tab/chat.json"), "in the Bin: not captured")
    try await links.update(cut: cut(false), roots: [], sources: [source])
    #expect(try Data(contentsOf: out) == written)
    // The list is missing, then the file too: the relationship stays.
    try await links.update(cut: .init(relationships: []), roots: [], sources: [source])
    try FileManager.default.removeItem(at: file)
    try await links.update(cut: .init(relationships: []), roots: [], sources: [source])
    #expect(try Data(contentsOf: out) == written)
    // Somebody took the saved file away: it is written again although nothing else changed.
    try FileManager.default.removeItem(at: out)
    try await links.update(cut: .init(relationships: []), roots: [], sources: [source])
    #expect(try Data(contentsOf: out) == written)
    gate.close()
  }

  // MARK: The round

  @Test func tenUnchangedRoundsDoNoFullPassAndTheNetDoesOneInHalfAnHour() async throws {
    let mac = try await Self.mac()
    let before = await mac.owner.fullPasses, cuts = mac.cuts.value
    #expect(before > 0)
    for _ in 0..<10 { await mac.round() }
    #expect(await mac.owner.fullPasses == before && mac.cuts.value == cuts)
    mac.now.value = mac.now.value.advanced(by: .seconds(29 * 60))
    #expect(try await mac.passes() == 0)
    mac.now.value = mac.now.value.advanced(by: .seconds(61))
    #expect(try await mac.passes() == 1)
    #expect(try await mac.passes() == 0)
    await mac.close()
  }

  @Test func aChangedListOrBinMarkOrSourceIsOneFullPass() async throws {
    let mac = try await Self.mac()
    let data = mac.data
    #expect(try await mac.passes { mac.relations.value = Self.relations(data: data, sessions: 6, paths: 20, apps: 3) } == 1)
    #expect(try await mac.passes { mac.relations.value = Self.relations(data: data, sessions: 6, paths: 21, apps: 3) } == 1)
    #expect(try await mac.passes { mac.relations.value = Self.relations(data: data, sessions: 6, paths: 21, apps: 3, binned: ["s2"]) } == 1)
    #expect(try await mac.passes { mac.relations.value = Self.relations(data: data, sessions: 6, paths: 21, apps: 3, binned: ["s2"], stamp: 7) } == 0)
    #expect(try await mac.passes() == 0)
    await mac.close()
  }

  @Test func theWatcherBringsANewChatAndAPictureWithoutARound() async throws {
    let mac = try await Self.mac()
    mac.pictures.value = true
    #expect(try await mac.passes() == 1, "the pictures may go up now")
    #expect(try await mac.passes() == 0)
    for (path, key) in [("session-chats/tab-new/chat.json", "file/session-chats/tab-new/chat.json"),
      ("browser-screenshots/one.png", "file/browser-screenshots/one.png"), ("project-logos/p.png", "file/project-logos/p.png")] {
      try mac.write(path, "new")
      for _ in 0..<100 { if await mac.outbox.paths().contains(key) { break }; try await Task.sleep(for: .milliseconds(50)) }
      #expect(await mac.outbox.paths().contains(key), "\(path)")
    }
    await mac.close()
  }

  @Test func aClosedGateCostsNoPassAndItsOpeningIsOne() async throws {
    let base = try Self.folder()
    let mac = try Mac(base, relations: Self.relations(data: base.appendingPathComponent("data"), sessions: 5, paths: 20, apps: 1))
    try mac.write("session-chats/tab-0/chat.json", "{}")
    mac.mayUpload.value = false
    try await mac.start()
    for _ in 0..<3 { await mac.round() }
    #expect(await mac.owner.fullPasses == 0)
    #expect(await mac.outbox.sent.isEmpty)
    mac.mayUpload.value = true
    // 1 Jan 2027: one pass, and now and then a second one in the same round. The pass keeps a copy of the chat for itself, and macOS
    // reports that copy as a change of the chat's own file; when the word comes while the pass runs, the owner looks once more.
    // It finds nothing new, so it copies nothing and is over: the chat went up once, and the rounds after it are quiet.
    await mac.round()
    #expect(await mac.owner.fullPasses >= 1)
    try await mac.settle()
    for _ in 0..<3 { #expect(try await mac.passes() == 0) }
    let sent = await mac.outbox.sent
    #expect(sent.filter { $0.source.recordId == "file/session-chats/tab-0/chat.json" }.count == 1)
    #expect(Set(sent.map(\.opId)).count == sent.count)
    await mac.close()
  }

  @Test func aHeldHandOverGoesAtTheNextRoundWithoutAFullPass() async throws {
    let base = try Self.folder(), key = "file/session-chats/tab-0/chat.json"
    let mac = try Mac(base, relations: Self.relations(data: base.appendingPathComponent("data"), sessions: 5, paths: 20, apps: 1))
    try mac.write("session-chats/tab-0/chat.json", "held")
    await mac.outbox.setQueued(1 << 40)
    try await mac.start()
    #expect(try await mac.passes() == 0)
    #expect(await mac.outbox.sent.isEmpty, "the upload queue is full")
    await mac.outbox.setQueued(0)
    #expect(try await mac.passes() == 0)
    #expect(await mac.outbox.paths().contains(key))
    await mac.close()
  }

  @Test func aPassThatFailedIsDoneAgainAtTheNextRound() async throws {
    let mac = try await Self.mac()
    let gate = mac.data.appendingPathComponent("session-chats/tab-locked/chat.json")
    try mac.write("session-chats/tab-locked/chat.json", "locked")
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: gate.path)
    try await Task.sleep(for: .seconds(1))
    #expect(try await mac.passes() >= 1)
    #expect(try await mac.passes() >= 1, "still not done: still owed")
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: gate.path)
    try await mac.settle()
    #expect(await mac.outbox.paths().contains("file/session-chats/tab-locked/chat.json"))
    #expect(try await mac.passes() == 0)
    await mac.close()
  }

  /// "This chat is waiting ..." and "This job's project folder is still arriving": tried again each round, also when no list
  /// changed and no folder said anything.
  @Test func whatWaitsIsPlacedAtTheRoundAfterItsCause() async throws {
    let other = UUID().uuidString.lowercased(), from = try Self.folder()
    let chats = from.appendingPathComponent("session-chats")
    try FileManager.default.createDirectory(at: chats.appendingPathComponent("tab-far"), withIntermediateDirectories: true)
    try Data(#"{"session":{"projectId":"p","cwd":"/far/away"}}"#.utf8).write(to: chats.appendingPathComponent("tab-far/job.json"))
    try Data(#"{"events":[]}"#.utf8).write(to: chats.appendingPathComponent("tab-far/chat.json"))
    let gate = BackendReleasedChatGate(); gate.open()
    let links = BackendCloudReleasedChatLinks(directory: from.appendingPathComponent("links"), device: other, gate: gate, isListed: { _, _ in true })
    let source = BackendCloudBrainFilesSource(sourceId: "session-chats", root: chats, include: ["**"], projection: .createOnly(transform: nil))
    try await links.update(cut: .init(relationships: [.init(path: chats.appendingPathComponent("tab-far"), recursive: true, session: "far", ref: "ref-far", binned: false)]),
      roots: [], sources: [source])
    let engine = try BackendCloudBrainFiles(inventoryRow: "I20", deviceId: other, stateRoot: from.appendingPathComponent("state"),
      sources: [try #require(links.source()), source])
    _ = try await engine.reconcile()
    var operations: [CloudOperation] = [], cursor: String?
    while let change = try await engine.localChange(after: cursor) { operations.append(change.operation); cursor = change.cursor }

    let mac = try await Self.mac()
    let adapter = try #require(await mac.outbox.owner(Self.i20))
    let prepared = try await adapter.validateIncoming(operations, files: [])
    _ = try await adapter.applyPrepared(prepared, origin: .init(deviceId: other, sequence: .init(1)))
    try await mac.settle()
    let chat = mac.data.appendingPathComponent("session-chats/tab-far/chat.json"), job = mac.data.appendingPathComponent("session-chats/tab-far/job.json")
    #expect(!FileManager.default.fileExists(atPath: chat.path), "its session is not listed")
    // Its session is listed now; the project's folder is not here yet.
    let old = mac.relations.value
    mac.relations.value = .init(rows: old.rows + [.init(ref: "ref-far", name: "Far", lastUsedAt: 1, project: nil, ai: "claude", machineName: "Far", machineOn: false,
      sessionId: "far")], listed: old.listed, state: old.state)
    #expect(try await mac.passes() >= 1)
    #expect(FileManager.default.fileExists(atPath: chat.path) && !FileManager.default.fileExists(atPath: job.path))
    try await mac.settle()
    // The folder arrived: nothing else says so, the round tries what waits.
    mac.project.value = mac.data.appendingPathComponent("project")
    await mac.round()
    #expect(try String(contentsOf: job, encoding: .utf8).contains("/data/project"))
    await mac.close(); try? FileManager.default.removeItem(at: from)
  }
}
