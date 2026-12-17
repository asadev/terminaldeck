import Foundation
import CryptoKit
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Two separate scratch Macs, the released account sync engine, signed/encrypted packs,
/// the real file/conversation adapters and actual B disk readback. No Arrival engine or app.
@Suite("Released Cloud — chats arrive on a clean signed-in Mac", .serialized)
struct ReleasedChatsTwoMacTests {
  typealias U = CloudUpgradeFromShip0220Tests
  typealias F = CloudBrainFilesFixture
  struct Mac {
    let owner: BackendCloudReleasedChats
    let engine: CloudSyncEngine
    let store: CloudSyncStore
    let directory: URL
  }
  static func signIn(_ f: F, name: String, device: String, keys: [String: P256.Signing.PrivateKey],
    service: CloudUpgradeFixtureService, profiles: [BackendAccountProfile] = [], project: URL? = nil,
    chatCut: @escaping @Sendable () async throws -> BackendCloudReleasedChatCut = { .init(relationships: []) },
    isListed: @escaping @Sendable (Set<String>, Set<String>) async -> Bool? = { _, _ in true },
    mayUpload: @escaping @Sendable () async -> Bool = { true }) async throws -> Mac {
    let data = f.url(name + "/data")
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    let directory = data.appendingPathComponent("cloud/" + U.subjectHash)
    let store = try CloudSyncStore(root: directory, subject: U.subject)
    let slot = CloudTrustFixtureSlot()
    let devices = keys.keys.sorted().map { id in CloudSyncJoiningMacTests.entry(id, keys[id]!, how: id == device ? "self" : "account") }
    slot.put(try CloudWire.canonical(BackendCloudTrustedList(subject: U.subject, revision: 1, devices: devices)))
    let engine = try U.engine(store, service: service, deviceId: device, key: keys[device]!,
      trust: BackendCloudTrustStore(subject: U.subject, slot: slot.port(), pressRefused: { false }), domains: BackendCloudReleasedChats.domains.union([BackendCloudKindsSettings.domain]))
    let content = try CloudSyncContent(subject: U.subject.sub, epoch: 1, keyProvider: { _ in U.rootKey })
    let home = f.url(name + "/home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let roots = BackendCloudReleasedChatHomes.homes(profiles: profiles, home: home, dataRoot: data, environment: [:])
    let owner = try BackendCloudReleasedChats(outbox: engine, content: content, deviceId: device,
      subjectHash: U.subjectHash, dataRoot: data, hootRoot: data.appendingPathComponent("hoot"),
      directory: directory.appendingPathComponent("released-chats"),
      ports: .init(homes: { roots }, projects: {
        project.map { [.init(projectId: "project", rootId: "root", path: $0)] } ?? []
      }, resolveProject: { id, root in id == "project" && root == "root" ? project : nil },
      mayUpload: mayUpload, chatCut: chatCut, isListed: isListed), rawArchive: true)
    try await owner.start(watch: false)
    return .init(owner: owner, engine: engine, store: store, directory: directory.appendingPathComponent("released-chats"))
  }
  static func send(_ mac: Mac) async throws {
    try await mac.owner.refresh()
    // Let the existing journal pumps finish their async handovers, then flush through the real core.
    for _ in 0..<1_000 {
      _ = try? await mac.engine.flush()
      try await Task.sleep(for: .milliseconds(20))
      if try await mac.engine.restoreProgress().queued == 0 { break }
    }
    try await Task.sleep(for: .milliseconds(50))
    _ = try await mac.engine.flush()
    #expect(try await mac.engine.restoreProgress().queued == 0)
  }
  static func nativeFiles(_ mac: Mac) throws -> [URL] {
    let root = mac.directory.appendingPathComponent("native-history")
    return try FileManager.default.subpathsOfDirectory(atPath: root.path)
      .filter { $0.contains("/provider-home/") && !$0.hasSuffix(".incoming") }
      .map { root.appendingPathComponent($0) }
      .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
  }

  @Test func providerNativeHistoriesArriveFromAllHomesWithV2OffAndSourceMacOff() async throws {
    let f = try F(); defer { f.close() }
    let inactive = BackendAccountProfile(id: "inactive", name: "Unused", provider: "claude",
      configDir: f.url("a/external-inactive").path, system: false, color: "", createdAt: 0)
    let rawClaude = Data((#"{"type":"user","sessionId":"old-chat","cwd":"/Users/A/project","message":{"role":"user","content":"old conversation"}}"# + "\n").utf8)
    let rawCodex = Data((#"{"type":"session_meta","payload":{"id":"thread-old","cwd":"/Users/A/project"}}"# + "\n" + String(repeating: "raw record\n", count: 120_000)).utf8)
    let rawGemini = Data(#"{"sessionId":"gemini-old","messages":[{"type":"user","content":"kept"}]}"#.utf8)
    try f.write("a/home/.claude/projects/p/old-chat.jsonl", data: rawClaude)
    try f.write("a/home/.claude/projects/p/old-chat/subagents/agent-a.jsonl", "helper history, also raw\n")
    try f.write("a/home/.claude/projects/p/old-chat/tool-results/tool.txt", "tool output\n")
    try f.write("a/home/.claude/history.jsonl", "all command history\n")
    try f.write("a/home/.codex/sessions/2020/01/01/rollout-old.jsonl", data: rawCodex)
    try f.write("a/home/.codex/archived_sessions/rollout-archived.jsonl", "archived\n")
    try f.write("a/home/.codex/session_index.jsonl", "index\n")
    try f.write("a/home/.gemini/tmp/project/chats/session-old.json", data: rawGemini)
    try f.write("a/external-inactive/projects/p/inactive.jsonl", "inactive raw\n")
    try f.write("a/data/agent-homes/claude/projects/p/scratch.jsonl", "scratch raw\n")
    let keys = [f.deviceA: P256.Signing.PrivateKey(), f.deviceB: P256.Signing.PrivateKey()]
    let service = CloudUpgradeFixtureService(device: f.deviceA)
    let a = try await Self.signIn(f, name: "a", device: f.deviceA, keys: keys, service: service, profiles: [inactive])
    try await Self.send(a)
    #expect(await service.segmentCount() > 0)
    await a.owner.stop(); await a.engine.stop() // B cannot borrow a live source or a session mover.
    await service.switchDevice(f.deviceB)
    let b = try await Self.signIn(f, name: "b", device: f.deviceB, keys: keys, service: service)
    try await b.owner.refresh()
    let files = try Self.nativeFiles(b)
    let bytes = try files.map { try Data(contentsOf: $0) }
    #expect(bytes.contains(rawClaude) && bytes.contains(rawCodex) && bytes.contains(rawGemini))
    for text in ["helper history, also raw\n", "tool output\n", "all command history\n", "archived\n", "index\n", "inactive raw\n", "scratch raw\n"] {
      #expect(bytes.contains(Data(text.utf8)), "B's native provider home holds \(text)")
    }
    #expect(files.count == 10)
    #expect(!f.exists("b/home/.claude/projects"), "an inert history must not touch an active CLI home")
    #expect(!f.exists("b/data/cloud-moves.json"), "no session was moved or launched")
    let before = try files.map { try Data(contentsOf: $0) }
    try await b.owner.refresh()
    #expect(try Self.nativeFiles(b).map { try Data(contentsOf: $0) } == before)
    await b.owner.stop(); await b.engine.stop()
  }

  /// S3 (review 7D): one conversation a clean Mac cannot place must not hold back the ones after it.
  /// It is kept aside, unmarked, and arrives on the next pass once it can be placed.
  @Test func oneChatThatCannotBePlacedIsKeptAsideAndTheOthersStillArrive() async throws {
    let f = try F(); defer { f.close() }
    let deviceC = UUID().uuidString.lowercased()
    for (folder, name) in [("p1", "one"), ("p2", "two"), ("p3", "three")] {
      try f.write("a/home/.claude/projects/\(folder)/\(name).jsonl",
        #"{"type":"user","sessionId":"\#(name)","cwd":"/Users/A/project","message":{"role":"user","content":"chat \#(name)"}}"# + "\n")
    }
    let keys = [f.deviceA: P256.Signing.PrivateKey(), f.deviceB: P256.Signing.PrivateKey(), deviceC: P256.Signing.PrivateKey()]
    let service = CloudUpgradeFixtureService(device: f.deviceA)
    let a = try await Self.signIn(f, name: "a", device: f.deviceA, keys: keys, service: service)
    try await Self.send(a)
    await a.owner.stop(); await a.engine.stop()
    // Clean Mac B receives all three; its archive shows the order a clean Mac places them in (ids are content hashes).
    await service.switchDevice(f.deviceB)
    let b = try await Self.signIn(f, name: "b", device: f.deviceB, keys: keys, service: service)
    try await b.owner.refresh()
    await b.owner.stop(); await b.engine.stop()
    let log = try BackendCloudConversationLog(directory: b.directory.appendingPathComponent("archive"), name: "index.log")
    let operations = try log.lines().filter { (try? NativeRPCValue.parseJSON($0).has("arrivalOriginal")) == false }
      .map { try JSONDecoder().decode(CloudOperation.self, from: $0) }
    let parents = Set(operations.flatMap(\.parents))
    let manifests = operations.filter { !parents.contains($0.opId) && $0.payload.raw["kind"].string == "file"
      && $0.payload.raw["relativePath"].string?.hasSuffix(".jsonl") == true }.sorted { $0.opId < $1.opId }
    try #require(manifests.count == 3, "manifests: \(manifests.count) of \(operations.count) operations")
    func target(_ m: CloudOperation, on mac: String) -> URL {
      let source = BackendCloudChats.hex(Data((m.originDevice + "/" + m.source.sourceId).utf8))
      return f.url(mac + "/data/cloud/" + U.subjectHash + "/released-chats/native-history/providers/claude/" + source + "/provider-home")
        .appendingPathComponent(m.payload.raw["relativePrefix"].string ?? "")
        .appendingPathComponent(m.payload.raw["relativePath"].string ?? "")
    }
    #expect(manifests.allSatisfy { FileManager.default.fileExists(atPath: target($0, on: "b").path) })
    // Clean Mac C: the second chat in that order cannot be placed (an empty folder where its file must go:
    // the rename fails, and the folder is never replaced). Planted before sign-in, which already places.
    let bad = target(manifests[1], on: "c")
    try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    await service.switchDevice(deviceC)
    let c = try await Self.signIn(f, name: "c", device: deviceC, keys: keys, service: service)
    try await c.owner.refresh()
    for good in [manifests[0], manifests[2]] {
      #expect(FileManager.default.fileExists(atPath: target(good, on: "c").path), "a later chat still arrives: \(target(good, on: "c").lastPathComponent)")
    }
    var isFolder: ObjCBool = false
    #expect(FileManager.default.fileExists(atPath: bad.path, isDirectory: &isFolder) && isFolder.boolValue, "nothing is overwritten")
    #expect(try Self.nativeFiles(c).count == 2)
    // The obstacle goes away; the next pass tries the kept-aside chat again.
    try FileManager.default.removeItem(at: bad)
    try await c.owner.refresh()
    let folder = ["one.jsonl": "p1", "two.jsonl": "p2", "three.jsonl": "p3"][bad.lastPathComponent] ?? "?"
    #expect(try Data(contentsOf: bad) == f.read("a/home/.claude/projects/\(folder)/" + bad.lastPathComponent))
    #expect(try Self.nativeFiles(c).count == 3)
    await c.owner.stop(); await c.engine.stop()
  }

  @Test func appHootJobsDraftsMediaAndKnowledgeArriveOnDiskWithoutSending() async throws {
    let f = try F(); defer { f.close() }
    let projectA = f.url("a/project"), projectB = f.url("b/project")
    try FileManager.default.createDirectory(at: projectA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: projectB, withIntermediateDirectories: true)
    let events = (1...6_001).map { HootChatEvent(conversationID: "old-hoot", turnID: "turn-\($0)", sequence: $0, provider: .claude,
      record: .text($0 % 2 == 0 ? .message : .user, "conversation from 2020, line \($0)"), at: 1_577_836_800_000) }
    let chat = try NativeRPCValue.object([.init("provider", .string("claude")), .init("conversationId", .string("old-hoot")),
      .init("events", .array(events.map(\.wireValue))), .init("queuedMessages", .array([.object([.init("text", .string("never send"))])])),
      .init("busy", .bool(true))]).encodedJSON()
    try f.write("a/data/hoot/chat.json", data: chat)
    try f.write("a/data/session-chats/tab-one/chat.json", data: chat)
    var jobInput = BackendCreateSessionInput(cwd: projectA.path, provider: "claude")
    jobInput.chat = true; jobInput.projectId = "project"
    let spawn = BackendSpawnSpec(provider: "claude", command: "", args: [], path: "")
    let meta = BackendSessionMeta(id: "job-1", input: jobInput, spawn: spawn)
    var job = BackendTeamChatRecord(session: meta, job: .init(fromID: "hoot", fromName: "Hoot", agentID: "worker", agentName: "Worker", title: "Kept job"), key: "tab-one")
    job.finishedAt = Date(timeIntervalSince1970: 1); job.result = "kept"
    job.historyPath = f.url("a/data/hoot-tasks/job-1/chat-claude.json").path
    job.resumeInput = jobInput; job.interruptedAt = Date(timeIntervalSince1970: 1)
    let rawJob = try JSONEncoder().encode(job)
    try f.write("a/data/session-chats/tab-one/job.json", data: rawJob)
    try f.write("a/data/session-chats/tab-one/composer-settings.json", #"{"model":"chosen"}"#)
    try f.write("a/data/session-chats/tab-one/composer-draft.json", #"{"text":"my unsent draft"}"#)
    let media = Data((0..<80_000).map { UInt8(truncatingIfNeeded: $0) })
    try f.write("a/data/session-chats/tab-one/media/image.bin", data: media)
    try f.write("a/data/hoot-tasks/job-1/chat-claude.json", data: chat)
    try f.write("a/data/hoot-lasting/wa-1/chat-claude.json", data: chat)
    try f.write("a/data/hoot-lasting/wa-1/media/p.bin", data: media)
    try f.write("a/data/chat-outgoing/draft.json", #"{"text":"never enqueue"}"#)
    try f.write("a/data/hoot/memory/MEMORY.md", "Hoot's knowledge\n")
    let keyA = BackendKnowledgeFormat.projectKey(projectA.resolvingSymlinksInPath().path)
    let keyB = BackendKnowledgeFormat.projectKey(projectB.resolvingSymlinksInPath().path)
    try f.write("a/data/knowledge/\(keyA)/project.json", data: NativeRPCValue.object([.init("project", .string(projectA.path))]).encodedJSON())
    try f.write("a/data/knowledge/\(keyA)/decision.md", "kept project knowledge\n")
    let original = chat
    let keys = [f.deviceA: P256.Signing.PrivateKey(), f.deviceB: P256.Signing.PrivateKey()]
    let service = CloudUpgradeFixtureService(device: f.deviceA)
    let a = try await Self.signIn(f, name: "a", device: f.deviceA, keys: keys, service: service, project: projectA)
    try await Self.send(a)
    await a.owner.stop(); await a.engine.stop()
    await service.switchDevice(f.deviceB)
    let b = try await Self.signIn(f, name: "b", device: f.deviceB, keys: keys, service: service, project: projectB)
    try await b.owner.refresh()
    for path in ["hoot/chat.json", "session-chats/tab-one/chat.json", "hoot-tasks/job-1/chat-claude.json", "hoot-lasting/wa-1/chat-claude.json"] {
      let restored = try NativeRPCValue.parseJSON(f.read("b/data/" + path), maximumBytes: 16 * 1024 * 1024)
      #expect(restored["events"].elements?.count == 6_001, "D21: no raw age/count cutoff")
      #expect(restored["queuedMessages"] == .missing && restored["busy"] == .missing)
    }
    let restoredJob = try JSONDecoder().decode(BackendTeamChatRecord.self, from: f.read("b/data/session-chats/tab-one/job.json"))
    #expect(restoredJob.session.cwd == projectB.path)
    #expect(restoredJob.historyPath == f.url("b/data/hoot-tasks/job-1/chat-claude.json").path)
    #expect(restoredJob.resumeInput == nil && restoredJob.interruptedAt == nil)
    let jobHistory = try BackendHootChatStore(file: URL(fileURLWithPath: try #require(restoredJob.historyPath)), provider: .claude)
    #expect(await jobHistory.time(ofSequence: 6_001) != nil)
    #expect(try f.read("a/data/session-chats/tab-one/job.json") == rawJob)
    #expect(try f.read("b/data/session-chats/tab-one/media/image.bin") == media)
    #expect(try f.read("b/data/hoot-lasting/wa-1/media/p.bin") == media)
    #expect(try f.read("b/data/session-chats/tab-one/composer-draft.json") == f.read("a/data/session-chats/tab-one/composer-draft.json"))
    #expect(try f.read("b/data/hoot/memory/MEMORY.md") == Data("Hoot's knowledge\n".utf8))
    #expect(try f.read("b/data/knowledge/\(keyB)/decision.md") == Data("kept project knowledge\n".utf8))
    #expect(try NativeRPCValue.parseJSON(f.read("b/data/knowledge/\(keyB)/project.json"))["project"].string == projectB.resolvingSymlinksInPath().path)
    #expect(!f.exists("b/data/chat-outgoing"), "draft bytes must not enter the sending queue")
    let retained = b.directory.appendingPathComponent("I20/retained/" + BackendCloudBrainMemoryHash.bytes(original))
    #expect(try Data(contentsOf: retained) == original, "the complete raw original, including unsent input, is retained")
    let reloaded = try BackendHootChatStore(file: f.url("b/data/hoot/chat.json"), provider: .claude)
    #expect(await reloaded.time(ofSequence: 1) != nil)
    #expect(await reloaded.time(ofSequence: 6_001) != nil)
    #expect(await reloaded.processPID == nil)
    #expect(!f.exists("b/data/cloud-moves.json"))
    await b.owner.stop(); await b.engine.stop()
  }

  @Test func whatsAppProfilesCursorAndOneReaderArriveThroughReleasedSettingsWithV2Off() async throws {
    let f = try F(); defer { f.close() }
    let keys = [f.deviceA: P256.Signing.PrivateKey(), f.deviceB: P256.Signing.PrivateKey()]
    let service = CloudUpgradeFixtureService(device: f.deviceA)
    let a = try await Self.signIn(f, name: "a", device: f.deviceA, keys: keys, service: service)
    let settingsA = BackendAppSettingsStore(userData: f.url("a/data"), writable: true)
    let waA = BackendWhatsAppSettingsStore(store: settingsA)
    var record = WhatsAppAgentRecord(id: "wa-kept", name: "Riley's WhatsApp", receiver: .hoot,
      readerID: "a", readerName: "Mac A", creator: WhatsAppEngineTests.him, offset: 987,
      addedAt: 1, sending: false)
    record.keyID = WhatsAppAgentIDs.fingerprint(WhatsAppEngineTests.keyA)
    try await waA.save(record)
    let kindsA = try #require(try BackendCloudKinds.make(enabledRows: ["I21"], cloudFolder: f.url("a/data/cloud"),
      subjectHash: U.subjectHash, deviceId: f.deviceA, serviceTime: { 1000125 }, taskStore: nil, projects: { [] },
      appSettings: settingsA, state: nil, fullAccess: { true }, newKindsOpen: { true }, every: nil))
    try await kindsA.activation.start(outbox: a.engine)
    try await Self.send(a)
    await kindsA.activation.stop(); await a.owner.stop(); await a.engine.stop()
    await service.switchDevice(f.deviceB)
    let b = try await Self.signIn(f, name: "b", device: f.deviceB, keys: keys, service: service)
    let settingsB = BackendAppSettingsStore(userData: f.url("b/data"), writable: true)
    let kindsB = try #require(try BackendCloudKinds.make(enabledRows: ["I21"], cloudFolder: f.url("b/data/cloud"),
      subjectHash: U.subjectHash, deviceId: f.deviceB, serviceTime: { 1000125 }, taskStore: nil, projects: { [] },
      appSettings: settingsB, state: nil, fullAccess: { true }, newKindsOpen: { true }, every: nil))
    try await kindsB.activation.start(outbox: b.engine)
    _ = try await b.engine.pull()
    let waB = BackendWhatsAppSettingsStore(store: settingsB)
    #expect(await waB.records() == [record])
    #expect(try Data(contentsOf: f.url("b/data/settings.json")).count > 0)
    let w = WAWorld()
    try await w.keys.setKey(WhatsAppEngineTests.keyA, for: record.id)
    let reader = BackendWhatsAppAgents(transport: w.wa, settings: waB, keys: w.keys,
      presence: WAPresence(me: w.macB, seen: w.seen), receivers: w.receivers, clock: w.clock.link)
    await w.seen.set("a", w.clock.date())
    await reader.reconcile()
    #expect(await reader.readHere().isEmpty, "sign-in does not steal an online reader")
    await w.seen.set("a", w.clock.date().addingTimeInterval(-11 * 60))
    await reader.reconcile()
    #expect(await reader.readHere() == [record.id])
    let arrived = try #require(await waB.records().first)
    #expect(arrived.readerID == "b" && arrived.receiver == record.receiver)
    #expect(arrived.offset == 987 && arrived.creator == record.creator && arrived.sending == false)
    #expect(await w.wa.sent.isEmpty)
    await reader.stop(); await kindsB.activation.stop(); await b.owner.stop(); await b.engine.stop()
  }


  @Test func aBinnedChatIsWithheldOnACleanMacAndPutBackUsesItsOriginalWithSourceOff() async throws {
    let f = try F(); defer { f.close() }
    let raw = f.url("a/home/.claude/projects/project/kept.jsonl")
    try f.write("a/home/.claude/projects/project/kept.jsonl", "raw original kept until explicitly deleted\n")
    try f.write("a/data/session-chats/tab/chat.json", #"{"provider":"claude","conversationId":"app-old","events":[]}"#)
    let service = CloudUpgradeFixtureService(device: f.deviceA)
    let legacy = CloudChatsTests.FakeService()
    let uploader = BackendCloudChatsUploader(send: legacy.send, directory: f.url("legacy-a"))
    let deleteA = BackendCloudChatsDeleteOwner(bin: { ref, session, action in
      await uploader.bin(session: session, ref: ref, action: action)
    }, file: f.url("legacy-a/bin.json"))
    let keys = [f.deviceA: P256.Signing.PrivateKey(), f.deviceB: P256.Signing.PrivateKey()]
    let app = f.url("a/data/session-chats/tab")
    let a = try await Self.signIn(f, name: "a", device: f.deviceA, keys: keys, service: service, chatCut: {
      let binned = await uploader.state.sessions["source-tab"]?.binned == true
      return .init(relationships: [
        .init(path: raw, recursive: false, session: "source-tab", ref: "source-ref", binned: binned),
        .init(path: app, recursive: true, session: "source-tab", ref: "source-ref", binned: binned)
      ])
    })
    try await Self.send(a)
    let item = CloudDeleteItem(id: "source-ref", kind: "chat", name: "Kept chat", place: "source-tab")
    _ = try await deleteA.deleteItems([item], scope: .everywhere,
      by: .init(by: .person, mac: "A", macName: "A", at: 1000, group: "kept-bin"))
    await a.owner.stop(); await a.engine.stop()
    await service.switchDevice(f.deviceB)
    let b = try await Self.signIn(f, name: "b", device: f.deviceB, keys: keys, service: service, isListed: { sessions, refs in
      guard sessions.contains("source-tab") || refs.contains("source-ref") else { return false }
      return legacy.lock.withLock { legacy.binned["source-ref"] == nil }
    })
    try await b.owner.refresh()
    #expect(try Self.nativeFiles(b).isEmpty)
    #expect(!f.exists("b/data/session-chats/tab/chat.json"))
    let uploaderB = BackendCloudChatsUploader(send: legacy.send, directory: f.url("legacy-b"))
    let deleteB = BackendCloudChatsDeleteOwner(bin: { ref, _, action in await uploaderB.bin(ref: ref, action: action) }, file: f.url("legacy-b/bin.json"))
    _ = try await deleteB.bringBack([item], to: .cloud)
    try await b.owner.refresh()
    let files = try Self.nativeFiles(b)
    #expect(files.contains { (try? Data(contentsOf: $0)) == Data("raw original kept until explicitly deleted\n".utf8) })
    // B holds the inert local projection of A's exact original (the raw original stays in I20's retained store).
    #expect(try f.read("b/data/session-chats/tab/chat.json")
      == BackendCloudBrainAppChats.neutralise("tab/chat.json", f.read("a/data/session-chats/tab/chat.json")))
    await b.owner.stop(); await b.engine.stop()
  }

  @Test func nativeChatUploadsUseTheReleasedEveryMacFormatGate() async throws {
    let f = try F(); defer { f.close() }
    try f.write("a/data/hoot/chat.json", #"{"provider":"claude","conversationId":"old","events":[]}"#)
    let service = CloudUpgradeFixtureService(device: f.deviceA)
    let open = CloudLeanFixture.Box(false)
    let a = try await Self.signIn(f, name: "a", device: f.deviceA,
      keys: [f.deviceA: P256.Signing.PrivateKey()], service: service, mayUpload: { open.value })
    try await a.owner.refresh()
    #expect(await service.segmentCount() == 0)
    open.value = true
    try await Self.send(a)
    #expect(await service.segmentCount() > 0)
    await a.owner.stop(); await a.engine.stop()
  }

}
