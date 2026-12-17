import Foundation
import CryptoKit
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("ArrivalAppChatTests")
struct ArrivalAppChatTests: Sendable {
  private typealias Chats = BackendArrivalAppChats
  private let device = "20000000-0000-4000-8000-000000000002"
  private let conversation = "fixture-conversation"
  private func paths(_ local: String = "/fixture/source") throws -> BackendArrivalPaths {
    try .init(anchors: [
      .init(identity: PortablePath(anchor: .deck), localPath: local),
      .init(identity: PortablePath(anchor: .project, projectId: "project", rootId: "root"), localPath: local + "/Project")
    ], inspect: { _ in .missing }, entries: { _ in [] })
  }
  private func identity(id: String = "chat", kind: Chats.Kind = .chat, file: String = "session-chats/tab/chat.json",
                        links: [String] = ["provider-chat"], fields: [PathField] = [], whatsapp: [Chats.WhatsAppHandoff] = []) throws -> Chats.Identity {
    .init(recordId: id, conversationId: conversation, kind: kind,
      file: try PortablePath(anchor: .deck, segments: file.split(separator: "/").map(String.init)),
      projectId: "project", rootId: "root", links: links,
      row: .init(id: conversation, name: "Keep my name", type: .chat, provider: .codex,
        profileId: "profile", providerConversationId: "provider-chat", projectId: "project"),
      whatsapp: whatsapp, pathFields: fields)
  }
  private func read(_ bytes: Data) -> @Sendable (Int64, Int) throws -> Data {
    { offset, count in
      guard offset >= 0, count >= 0 else { throw Chats.Failure.invalidRange }
      guard offset < Int64(bytes.count) else { return Data() }
      return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
    }
  }
  private func source(_ bytes: Data, identity: Chats.Identity? = nil, relative: String = "tab/chat.json",
                      owner: Chats.Owner = .app, sourceId: String = "session-chats", unchanged: Bool = true) throws -> Chats.Source {
    let identity = try identity ?? self.identity()
    let reading = read(bytes)
    return .init(owner: owner, sourceId: sourceId, relative: relative, identity: identity, length: Int64(bytes.count), modifiedAt: 1,
      open: { .init(length: Int64(bytes.count), read: reading, unchanged: { unchanged }) })
  }
  private func capture(_ sources: [Chats.Source], _ memory: Memory, previous: [Chats.Record] = [], complete: Bool = true,
                       expected: Set<String>? = nil, enumerated: Set<String>? = nil,
                       disposition: BackendArrivalChats.CaptureDisposition = .active) async throws -> Chats.Snapshot {
    let ids = expected ?? Set(sources.map(\.sourceId))
    let cut = Chats.Inventory(sources: sources, enumerated: enumerated ?? ids, complete: complete)
    return try await Chats.capture(previous: previous, by: device, keyEpoch: 1,
      ports: .init(paths: paths(), sourceIds: ids, inventory: { cut }, disposition: { _ in disposition },
        store: { try memory.store($0, version: $1, raw: $2, offset: $3, length: $4, hash: $5) }))
  }
  private func record(_ bytes: Data, _ memory: Memory,
                      identity: Chats.Identity? = nil, relative: String = "tab/chat.json", owner: Chats.Owner = .app,
                      sourceId: String = "session-chats") async throws -> Chats.Record {
    let snapshot = try await capture([source(bytes, identity: identity, relative: relative, owner: owner, sourceId: sourceId)], memory)
    #expect(snapshot.complete)
    return try #require(snapshot.records.first)
  }
  private func record(_ memory: Memory) async throws -> Chats.Record {
    try await record(Data("{\"events\":[]}".utf8), memory)
  }
  private func placePorts(_ memory: Memory, active: Bool = false, archive: Bool = false,
                          destination: String = "session-chats/tab/chat.json", mark: ArrivalLocalDisposition = .required,
                          wrongLinks: Bool = false, receiverPaths: BackendArrivalPaths? = nil, knowledgeRoot: PortablePath? = nil) throws -> Chats.PlacePorts {
    let target = Chats.Target(root: try PortablePath(anchor: .deck),
      destination: try PortablePath(anchor: .deck, segments: destination.split(separator: "/").map(String.init)),
      revision: "fixture-revision", active: active, inertArchive: archive, knowledgeRoot: knowledgeRoot)
    return .init(paths: try receiverPaths ?? paths("/fixture/receiver"), disposition: { _ in mark }, raw: { memory.receive($0) },
      retain: { memory.keep($0) }, target: { _ in target }, commit: { try memory.commit($0) }, readBack: { plan in
        let bytes = try #require(memory.output(plan.record.identity.recordId))
        let hash = try plan.projection.normalizedHash(entry: plan.entry, read: self.read(bytes))
        let links: Chats.Identity
        if wrongLinks { links = try self.identity(id: "wrong") } else { links = plan.record.identity }
        return .init(normalizedSha256: hash, links: links)
      })
  }

  @Test func fixture534FilesKeepsMediaConversationProviderAndProjectLinks() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let media = scratch.root.appendingPathComponent("tab/media")
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    let raw = Data("{\"conversationId\":\"fixture-conversation\",\"events\":[{\"file\":\"media/picture-0.png\"}],\"queuedMessages\":[{\"text\":\"do not send\"}]}".utf8)
    try raw.write(to: scratch.root.appendingPathComponent("tab/chat.json"))
    for index in 0..<533 { try Data([UInt8(index % 255), 0, 255]).write(to: media.appendingPathComponent("picture-\(index).png")) }
    let descriptor = try #require(BackendCloudBrainAppChats.sources(dataRoot: scratch.root.deletingLastPathComponent(), hootRoot: scratch.root)
      .first { $0.sourceId == "session-chats" })
    let root = BackendCloudBrainFilesSource(sourceId: descriptor.sourceId, root: scratch.root,
      include: descriptor.include, exclude: descriptor.exclude, projection: descriptor.projection)
    let inventory = try await Chats.inventory([.init(owner: .app, source: root, identify: { relative in
      let chat = relative == "tab/chat.json"
      return try self.identity(id: chat ? "chat" : "media-" + CloudSyncBytes.hash(Data(relative.utf8)),
        kind: chat ? .chat : .attachment, file: "session-chats/" + relative, links: chat ? ["provider-chat"] : ["chat", "provider-chat"])
    })])
    #expect(inventory.complete)
    #expect(inventory.sources.count == 534)
    let memory = Memory()
    let snapshot = try await capture(inventory.sources, memory, expected: ["session-chats"], enumerated: inventory.enumerated)
    #expect(snapshot.complete)
    #expect(snapshot.records.count == 534)
    for item in snapshot.records {
      #expect(item.identity.projectId == "project")
      #expect(item.identity.row?.providerConversationId == "provider-chat")
      #expect(try Chats.decode(item.entry()) == item)
      let destination = item.identity.file.segments.joined(separator: "/")
      _ = try await Chats.place(item, ports: placePorts(memory, destination: destination))
      if item.identity.kind == .attachment {
        #expect(item.identity.links.contains("chat"))
        #expect(CloudSyncBytes.hash(try #require(memory.output(item.identity.recordId))) == item.rawSha256)
      }
    }
    let chat = try #require(memory.output("chat"))
    let value = try NativeRPCValue.parseJSON(chat)
    #expect(value["events"].elements?.first?["file"].string == "media/picture-0.png")
    #expect(value["queuedMessages"].isNullish)
    #expect(memory.commits == 534)
  }

  @Test func hootSpecsPicturesAndProjectLogsAreNotDiscardedByExtension() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let data = scratch.root.appendingPathComponent("data")
    let hoot = scratch.root.appendingPathComponent("hoot")
    for relative in ["specs/a.md", "specs/picture.png", "specs/tool.json", "runs/work.log", "memory/note.md"] {
      let file = hoot.appendingPathComponent(relative)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      let content = relative.hasSuffix(".json") ? Data("{\"pid\":\"a meaningful spec field\",\"queuedMessages\":[]}".utf8) : Data([0, 33, 255])
      try content.write(to: file)
    }
    let sources = BackendCloudBrainFlow.sources(dataRoot: data, hootRoot: hoot, projects: [], resolveProject: { _, _ in nil })
    let root = try #require(sources.first { $0.sourceId == "hoot" })
    let inventory = try await Chats.inventory([.init(owner: .hootKnowledge, source: root, identify: { relative in
      try self.identity(id: CloudSyncBytes.hash(Data(relative.utf8)), kind: relative.hasSuffix(".png") ? .screenshot : .spec,
        file: "hoot/" + relative)
    })])
    #expect(inventory.complete)
    #expect(Set(inventory.sources.map(\.relative)) == ["specs/a.md", "specs/picture.png", "specs/tool.json", "runs/work.log", "memory/note.md"])
    let memory = Memory()
    let snapshot = try await capture(inventory.sources, memory)
    #expect(snapshot.complete)
    for record in snapshot.records {
      _ = try await Chats.place(record, ports: placePorts(memory, destination: "hoot/" + record.relative))
      #expect(record.inventoryRow == "I08")
      let expected = record.relative.hasSuffix(".json") ? Data("{\"pid\":\"a meaningful spec field\",\"queuedMessages\":[]}".utf8) : Data([0, 33, 255])
      #expect(memory.output(record.identity.recordId) == expected)
    }
  }

  @Test func runtimeFieldsDisappearButProseAndRawHashSurvive() async throws {
    let bytes = Data("{\"pid\":77,\"socket\":\"/fixture/socket\",\"queuedMessages\":[\"never send\"],\"busy\":true,\"events\":[{\"text\":\"pid socket queuedMessages\",\"pid\":19}]}".utf8)
    let memory = Memory()
    let record = try await record(bytes, memory)
    #expect(record.rawSha256 == CloudSyncBytes.hash(bytes))
    #expect(record.rawSha256 != record.normalizedSha256)
    _ = try await Chats.place(record, ports: placePorts(memory))
    let value = try NativeRPCValue.parseJSON(#require(memory.output("chat")))
    for key in ["pid", "socket", "queuedMessages", "busy"] { #expect(value[key].isNullish) }
    #expect(value["events"].elements?.first?["pid"].number == 19)
    #expect(value["events"].elements?.first?["text"].string == "pid socket queuedMessages")
    #expect(memory.cached(record) == bytes)
  }

  @Test func jobResumeAndRuntimeStateAreNeutralised() async throws {
    let bytes = Data("{\"resumeInput\":{\"cwd\":\"/fixture/old\"},\"interruptedAt\":10,\"turnID\":\"old\",\"cursor\":12,\"hostPID\":44,\"name\":\"my job\"}".utf8)
    let memory = Memory()
    let item = try await record(bytes, memory, relative: "tab/job.json")
    _ = try await Chats.place(item, ports: placePorts(memory, destination: "session-chats/tab/job.json"))
    let value = try NativeRPCValue.parseJSON(#require(memory.output("chat")))
    #expect(value["name"].string == "my job")
    for key in ["resumeInput", "interruptedAt", "turnID", "cursor", "hostPID"] { #expect(value[key].isNullish) }
  }

  @Test func draftIsReadableInArchiveAndNeverDelivered() async throws {
    let bytes = Data("{\"text\":\"unsent draft\",\"queuedMessages\":[\"unsent\"]}".utf8)
    let memory = Memory()
    let item = try await record(bytes, memory, identity: identity(kind: .draft, file: "chat-outgoing/request.json"),
      relative: "request.json", sourceId: "drafts/outgoing")
    #expect(item.priority == 0)
    #expect(item.archiveOnly)
    _ = try await Chats.place(item, ports: placePorts(memory, archive: true, destination: "CloudArchive/draft.json"))
    #expect(try NativeRPCValue.parseJSON(#require(memory.output("chat")))["text"].string == "unsent draft")
    #expect(memory.cached(item) == bytes)
    #expect(memory.commits == 1)
  }

  @Test(arguments: ["delivery-requests/a.json", "chat-outgoing/a.json", "session-chats/delivery-requests/a.json"])
  func draftCannotEnterAnyDeliveryQueue(destination: String) async throws {
    let memory = Memory()
    let item = try await record(Data("{\"text\":\"unsent\"}".utf8), memory, identity: identity(kind: .draft))
    await #expect(throws: Chats.Failure.ownerConflict) {
      try await Chats.place(item, ports: placePorts(memory, archive: true, destination: destination))
    }
    #expect(memory.commits == 0)
  }

  @Test func draftCannotBeMarkedLiveEvenAtSafePath() async throws {
    let memory = Memory()
    let item = try await record(Data("{}".utf8), memory, identity: identity(kind: .draft))
    await #expect(throws: Chats.Failure.ownerConflict) { try await Chats.place(item, ports: placePorts(memory)) }
    #expect(memory.commits == 0)
  }

  @Test func activeChatIsRetainedWithoutChangingIt() async throws {
    let memory = Memory()
    let item = try await record(memory)
    await #expect(throws: Chats.Failure.ownerConflict) { try await Chats.place(item, ports: placePorts(memory, active: true)) }
    #expect(memory.commits == 0)
    #expect(memory.retained == [item.versionId])
  }

  @Test func pathProjectionKeepsRawAndNormalizedHashesAndMessageText() async throws {
    let memory = Memory()
    let project = try PortablePath(anchor: .project, projectId: "project", rootId: "root")
    let meta = try identity(fields: [.init(pointer: "/cwd", syntax: .json, path: project)])
    let bytes = Data("{\"cwd\":\"/fixture/source/Project\",\"text\":\"/fixture/source/Project stays in my message\"}".utf8)
    let item = try await record(bytes, memory, identity: meta)
    _ = try await Chats.place(item, ports: placePorts(memory))
    let value = try NativeRPCValue.parseJSON(#require(memory.output("chat")))
    #expect(value["cwd"].string == "/fixture/receiver/Project")
    #expect(value["text"].string == "/fixture/source/Project stays in my message")
    #expect(item.rawSha256 == CloudSyncBytes.hash(bytes))
    #expect(item.normalizedSha256 != item.rawSha256)
  }

  @Test func knowledgeUsesExistingProjectKeyAndDeclaredProjectLeaf() async throws {
    let memory = Memory()
    let bytes = Data("{\"project\":\"/fixture/source/Project\",\"title\":\"keep /fixture/source/Project\"}".utf8)
    let item = try await record(bytes, memory, relative: "old-key/project.json", owner: .knowledge, sourceId: "knowledge")
    #expect(item.inventoryRow == "I08")
    #expect(item.kind == "memory")
    #expect(try item.entry().payload.raw["row"].string == "I08")
    let root = URL(fileURLWithPath: "/fixture/receiver/knowledge")
    let project = URL(fileURLWithPath: "/fixture/receiver/Project")
    let destination = try BackendCloudBrainFlow.knowledgePath(relative: item.relative, project: project, knowledgeRoot: root)
    #expect(destination.deletingLastPathComponent().lastPathComponent == BackendKnowledgeFormat.projectKey(project.path))
    _ = try await Chats.place(item, ports: placePorts(memory, destination: "knowledge/" + destination.deletingLastPathComponent().lastPathComponent + "/project.json",
      knowledgeRoot: PortablePath(anchor: .deck, segments: ["knowledge"])))
    let value = try NativeRPCValue.parseJSON(#require(memory.output("chat")))
    #expect(value["project"].string == project.path)
    #expect(value["title"].string == "keep /fixture/source/Project")
  }

  @Test func flowReadingPositionsAndHelpersStayArchived() async throws {
    let memory = Memory()
    let item = try await record(Data("{\"offset\":777,\"inode\":44}".utf8), memory,
      relative: "flow-state.json", owner: .flow, sourceId: "flow")
    #expect(item.archiveOnly)
    await #expect(throws: Chats.Failure.ownerConflict) { try await Chats.place(item, ports: placePorts(memory)) }
    _ = try await Chats.place(item, ports: placePorts(memory, archive: true, destination: "CloudArchive/flow.json"))
    #expect(try NativeRPCValue.parseJSON(#require(memory.output("chat")))["offset"].number == 777)
  }

  @Test func providerKnowledgeUsesI07WithoutScanningProviderAuthentication() async throws {
    let memory = Memory()
    let meta = try identity(kind: .spec, file: "knowledge/provider/note.md")
    let item = try await record(Data("Remember every project".utf8), memory, identity: meta,
      relative: "memory/note.md", owner: .providerKnowledge, sourceId: "provider-knowledge")
    #expect(item.inventoryRow == "I07")
    #expect(try item.entry().payload.raw["entityId"].string == "chat")
    #expect(try Chats.decode(item.entry()) == item)
  }

  @Test func zeroRootMustBeEnumeratedAndMissingRootStaysUnknown() async throws {
    let memory = Memory()
    let empty = try await capture([], memory, expected: ["empty"], enumerated: ["empty"])
    #expect(empty.complete)
    let missing = try await capture([], memory, expected: ["empty"], enumerated: [])
    #expect(!missing.complete)
  }

  @Test func absentFilesAndIncompleteCutsKeepPreviouslyPublishedHeads() async throws {
    let memory = Memory()
    let item = try await record(memory)
    for complete in [true, false] {
      let cut = try await capture([], memory, previous: [item], complete: complete, expected: ["session-chats"])
      #expect(cut.records == [item])
      #expect(cut.complete == complete)
    }
  }

  @Test(arguments: [ArrivalLocalDisposition.notOnThisDevice, .syncOff, .onlyOnThisDevice])
  func localChoicesDoNotFetchOrPlace(mark: ArrivalLocalDisposition) async throws {
    let memory = Memory()
    let item = try await record(memory)
    let result = try await Chats.place(item, ports: placePorts(memory, mark: mark))
    guard case .intentionallyAbsent(let actual) = result else {
      Issue.record("Local disposition was ignored")
      return
    }
    #expect(actual == mark)
    #expect(memory.fetchCount == 0)
    #expect(memory.commits == 0)
  }

  @Test func localOnlyCaptureDoesNotSealChangedBytesAgain() async throws {
    let memory = Memory()
    let original = try await record(memory)
    let count = memory.storeCount
    let changed = try source(Data("{\"events\":[\"local edit\"]}".utf8))
    let snapshot = try await capture([changed], memory, previous: [original], disposition: .withheld)
    #expect(snapshot.records == [original])
    #expect(memory.storeCount == count)
  }

  @Test(arguments: ["auth.json", "nested/credentials.json", "nested/oauth_creds.json", ".codex/config.toml", "hooks.json", ".ssh/id_ed25519"])
  func authenticationNeverReachesOpenOrSeal(relative: String) async throws {
    let memory = Memory()
    let input = Chats.Source(owner: .app, sourceId: "session-chats", relative: relative, identity: try identity(), length: 1, modifiedAt: 1,
      open: {
        Issue.record("Authentication export attempted")
        throw Chats.Failure.invalidRecord
      })
    let snapshot = try await capture([input], memory)
    #expect(!snapshot.complete)
    #expect(snapshot.records.isEmpty)
    #expect(memory.storeCount == 0)
  }

  @Test func changedSourceIsWaitingAndKeepsPreviousHead() async throws {
    let memory = Memory()
    let old = try await record(memory)
    let input = try source(Data("{\"text\":\"changed\"}".utf8), unchanged: false)
    let snapshot = try await capture([input], memory, previous: [old])
    #expect(!snapshot.complete)
    #expect(snapshot.records == [old])
    #expect(snapshot.waiting == ["chat"])
  }

  @Test func malformedChatJsonIsNeverCopiedLive() async throws {
    let memory = Memory()
    let snapshot = try await capture([source(Data("{broken".utf8))], memory)
    #expect(!snapshot.complete)
    #expect(snapshot.records.isEmpty)
    #expect(memory.storeCount == 0)
  }

  @Test func unchangedCaptureReusesSealedReferences() async throws {
    let memory = Memory()
    let old = try await record(memory)
    let count = memory.storeCount
    let cut = try await capture([source(Data("{\"events\":[]}".utf8))], memory, previous: [old])
    #expect(cut.records == [old])
    #expect(memory.storeCount == count)
  }

  @Test func cachedReceiveDoesNotDownloadAgain() async throws {
    let memory = Memory()
    let item = try await record(memory)
    #expect(try await Chats.receive(item, ports: memory.receive(item)).verified)
    let count = memory.fetchCount
    #expect(try await Chats.receive(item, ports: memory.receive(item)).verified)
    #expect(memory.fetchCount == count)
  }

  @Test func corruptPartRetriesOnlyThatPart() async throws {
    let memory = Memory()
    let bytes = Data([1, 2, 3, 4, 5, 6])
    let meta = try identity(kind: .attachment, file: "session-chats/tab/media/a.bin")
    let original = try await record(bytes, memory, identity: meta, relative: "tab/media/a.bin")
    let input = try source(bytes, identity: meta, relative: "tab/media/a.bin")
    let raw = try input.open()
    var ranges: [Chats.Range] = []
    for offset in [0, 3] {
      let hash = CloudSyncBytes.hash(bytes.subdata(in: offset..<offset + 3))
      let slice = try memory.store(input, version: original.versionId, raw: raw, offset: Int64(offset), length: 3, hash: hash)
      ranges.append(.init(offset: Int64(offset), length: 3, sha256: hash, slice: slice, sourceVersionId: original.versionId))
    }
    let item = replaceRanges(original, ranges)
    memory.corrupt(ranges[1].slice.bundleId)
    let first = try await Chats.receive(item, ports: memory.receive(item))
    #expect(!first.verified)
    #expect(first.retryParts == [.init(bundleId: ranges[1].slice.bundleId, partNumber: 1)])
    let fetched = memory.fetchCount
    #expect(try await Chats.receive(item, ports: memory.receive(item)).verified)
    #expect(memory.fetchCount == fetched + 1)
  }

  @Test func linkReadBackMismatchCannotBecomeVerified() async throws {
    let memory = Memory()
    let item = try await record(memory)
    await #expect(throws: Chats.Failure.ownerVerification) {
      try await Chats.place(item, ports: placePorts(memory, wrongLinks: true))
    }
  }

  @Test func removedRecordCannotBeOpenedAsOrdinaryChatAndKeepsManualBinAttribution() async throws {
    let memory = Memory()
    let item = try await record(memory)
    let marker = ArrivalRemoval(intentId: "30000000-0000-4000-8000-000000000003", by: "ai", at: 5,
      scope: "everywhere", mac: device, session: "fixture-session", agent: "fixture-agent", group: "60000000-0000-4000-8000-000000000006",
      place: CloudValue(.string("fixture-place")))
    let entry = try item.entry(removed: marker)
    #expect(throws: Chats.Failure.invalidRecord) { try Chats.decode(entry) }
    let sink = RemovalSink()
    try await Chats.remove(entry, committedAt: 10, ports: .init(apply: { await sink.save($0, $1, $2) }))
    let saved = try #require(await sink.value)
    #expect(saved.0 == item)
    #expect(saved.1.scope == .everywhere)
    #expect(saved.1.agent == "fixture-agent")
    #expect(saved.1.group == "60000000-0000-4000-8000-000000000006")
    #expect(saved.2 == 10 + CloudBinGroup.retentionMilliseconds)
  }

  @Test func sharedSessionRowsKeepNamesTypesAndAgentStartedOrFailedEntries() throws {
    let rows: [Chats.SessionRow] = [
      .init(id: "failed", name: "My failed job", type: .chat),
      .init(id: "agent-started", name: "Keep this name when moved", type: .terminal),
      .init(id: "earlier", name: "Earlier chat", type: .chat)
    ]
    #expect(try Chats.sessionRows(rows) == rows)
    #expect(throws: Chats.Failure.invalidRecord) { try Chats.sessionRows(rows + [rows[0]]) }
  }

  @Test func whatsappHandoffKeepsOffsetSendingAndOneExistingReaderPath() async throws {
    let memory = Memory()
    let handoff = try whatsapp()
    let item = try await record(Data("{}".utf8), memory, identity: identity(whatsapp: [handoff]))
    let owner = WhatsAppOwner(handoff.record)
    try await Chats.handoff(item, localSessionId: "local-session", ports: .init(
      merge: { incoming, _ in await owner.merge(incoming) },
      sessionArrived: { await owner.arrived($0, $1, $2) }, readBack: { await owner.read($0) }))
    let saved = await owner.value
    #expect(saved.offset == 1234)
    #expect(saved.sending == false)
    #expect(saved.creator == "user:fixture")
    #expect(saved.keyID == "non-secret-fingerprint")
    #expect(saved.readerID == "fixture-device")
    #expect(await owner.moves == 1)
    #expect(saved.receiver.sameTarget(.session(id: "local-session", name: "")))
  }

  @Test func newerWhatsappReceiverChoiceIsNeverReattachedByOldChat() async throws {
    let memory = Memory()
    let handoff = try whatsapp()
    let item = try await record(Data("{}".utf8), memory, identity: identity(whatsapp: [handoff]))
    var newer = handoff.record
    newer.receiver = .hoot
    newer.cloudSessionID = nil
    let owner = WhatsAppOwner(newer)
    try await Chats.handoff(item, localSessionId: "local-session", ports: .init(
      merge: { _, _ in await owner.value },
      sessionArrived: { await owner.arrived($0, $1, $2) }, readBack: { await owner.read($0) }))
    #expect(await owner.moves == 0)
  }

  @Test func newEngineHistoryMediaAndDurableSelectionAreIncluded() throws {
    let roots = BackendCloudBrainAppChats.sources(dataRoot: URL(fileURLWithPath: "/fixture/data"), hootRoot: URL(fileURLWithPath: "/fixture/hoot"))
    let sessions = try #require(roots.first { $0.sourceId == "session-chats" })
    for relative in ["tab/new-engine/chat.json", "tab/new-engine/chat-codex.json", "tab/new-engine/media/p.png", "tab/new-engine/active"] {
      #expect(sessions.included(relative))
    }
    #expect(!sessions.included("delivery-requests/a.json"))
    #expect(!sessions.included("tab/host.pid"))
  }

  @Test func appMediaCaptureUsesBoundedReadsAcrossBuffers() async throws {
    let memory = Memory()
    let bytes = Data(repeating: 31, count: BackendArrivalChatPaths.bufferBytes * 3 + 7)
    let reading = read(bytes)
    let input = Chats.Source(owner: .app, sourceId: "session-chats", relative: "tab/media/large.bin",
      identity: try identity(kind: .attachment, file: "session-chats/tab/media/large.bin"), length: Int64(bytes.count), modifiedAt: 1,
      open: { .init(length: Int64(bytes.count), read: { position, count in
        #expect(count <= BackendArrivalChatPaths.bufferBytes)
        return try reading(position, count)
      }, unchanged: { true }) })
    let snapshot = try await capture([input], memory)
    #expect(snapshot.complete)
    let item = try #require(snapshot.records.first)
    _ = try await Chats.place(item, ports: placePorts(memory, destination: "session-chats/tab/media/large.bin"))
    #expect(memory.output("chat") == bytes)
  }

  @Test func decimalWhatsappCursorSurvivesCanonicalPayloadWithoutRounding() throws {
    var record = try whatsapp().record
    record.offset = 9_007_199_254_740_993
    let carrier = Chats.WhatsAppHandoff(record: record)
    let encoded = try CloudWire.canonical(carrier)
    let value = try NativeRPCValue.parseJSON(encoded)
    #expect(value["offset"].string == "9007199254740993")
    #expect(try CloudWire.decode(Chats.WhatsAppHandoff.self, from: encoded).record.offset == record.offset)
  }

  @Test func cancelledCaptureDoesNotReportHereOrLosePublishedData() async throws {
    let memory = Memory()
    let input = Chats.Source(owner: .app, sourceId: "session-chats", relative: "tab/chat.json", identity: try identity(),
      length: 2, modifiedAt: 1, open: { throw CancellationError() })
    await #expect(throws: CancellationError.self) { try await capture([input], memory) }
    #expect(memory.storeCount == 0)
  }

  @Test func actualAtomicOwnerWritesProjectedChatInScratchOnly() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let input = Data("{\"pid\":77,\"queuedMessages\":[\"do not send\"],\"text\":\"kept\"}".utf8)
    let item = try await record(input, memory)
    let result = try await Chats.place(item, ports: atomicPorts(memory, root: scratch.root))
    guard case .verified = result else {
      Issue.record("No placement receipt")
      return
    }
    let bytes = try Data(contentsOf: scratch.root.appendingPathComponent("session-chats/tab/chat.json"))
    let value = try NativeRPCValue.parseJSON(bytes)
    #expect(value["text"].string == "kept")
    #expect(value["pid"].isNullish)
    #expect(value["queuedMessages"].isNullish)
    #expect(memory.cached(item) == input)
  }

  @Test func ownerRechecksAnActiveChatAfterTargetSnapshot() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let file = scratch.root.appendingPathComponent("session-chats/tab/chat.json")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let live = Data("{\"text\":\"live edit\"}".utf8)
    try live.write(to: file)
    let memory = Memory()
    let item = try await record(memory)
    await #expect(throws: Chats.Failure.ownerConflict) {
      try await Chats.place(item, ports: atomicPorts(memory, root: scratch.root, activeAtCommit: true))
    }
    #expect(try Data(contentsOf: file) == live)
  }

  @Test func sharedSealedBundleRestoresChatAndPictureAndRejectsWrongProvenance() async throws {
    let memory = Memory()
    let chat = try await record(Data("{}".utf8), memory)
    let pictureBytes = Data([0, 255, 1, 127])
    let picture = try await record(pictureBytes, memory, identity: identity(id: "picture", kind: .attachment,
      file: "session-chats/tab/media/p.png", links: ["chat"]), relative: "tab/media/p.png")
    let inputs: [(Chats.Record, Data)] = [(chat, Data("{}".utf8)), (picture, pictureBytes)]
    let key = Data(repeating: 0x42, count: 32)
    let signing = P256.Signing.PrivateKey()
    let author = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let subject = "40000000-0000-4000-8000-000000000004"
    var payload = Data()
    var manifest: [ArrivalManifestSlice] = []
    for (item, bytes) in inputs {
      manifest.append(.init(entryId: item.identity.recordId, versionId: item.versionId, fileOffset: .zero,
        partOffset: try .init(Int64(payload.count)), length: try .init(Int64(bytes.count)), sha256: CloudSyncBytes.hash(bytes)))
      payload.append(bytes)
    }
    let completePayload = payload
    let reading = read(completePayload)
    let sealed = try await CloudArrivalBundle(context: .init(subject: subject, projectId: "project", kind: "app-chats",
      storageClass: .brain, keyEpoch: 1, createdBy: device, createdAt: 1)).seal(manifest: manifest, rootKey: key,
      signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) }, read: reading)
    let parts = SealedParts(sealed: sealed, author: author)
    for (index, pair) in inputs.enumerated() {
      let line = manifest[index]
      let slice = ArrivalSlice(bundleId: sealed.descriptor.bundleId, partNumber: 1, offset: line.partOffset, length: line.length, sha256: line.sha256)
      let range = Chats.Range(offset: 0, length: pair.1.count, sha256: line.sha256, slice: slice, sourceVersionId: pair.0.versionId)
      let item = replaceRanges(pair.0, [range])
      let downloaded = try await Chats.download(item, range: range, subject: subject, parts: parts, unlock: KeyPort(key: key))
      #expect(downloaded == pair.1)
    }
    let wrongSlice = ArrivalSlice(bundleId: sealed.descriptor.bundleId, partNumber: 1, offset: manifest[1].partOffset,
      length: manifest[1].length, sha256: manifest[1].sha256)
    let wrong = Chats.Range(offset: 0, length: pictureBytes.count, sha256: wrongSlice.sha256, slice: wrongSlice, sourceVersionId: picture.versionId)
    // A valid slice cannot be replayed under a different conversation identity/version.
    let forged = Chats.Record(owner: picture.owner, sourceId: picture.sourceId, relative: picture.relative,
      identity: try identity(id: "different", kind: .attachment, file: "session-chats/tab/media/other.png"), rawBytes: picture.rawBytes,
      rawSha256: picture.rawSha256, normalizedSha256: picture.normalizedSha256, ranges: [wrong], versionId: picture.versionId,
      parents: [], originDeviceId: device, modifiedAt: 1, keyEpoch: 1)
    await #expect(throws: Chats.Failure.invalidRange) {
      try await Chats.download(forged, range: wrong, subject: subject, parts: parts, unlock: KeyPort(key: key))
    }
  }

  private func atomicPorts(_ memory: Memory, root: URL, activeAtCommit: Bool = false) throws -> Chats.PlacePorts {
    let paths = try self.paths(root.path)
    let target = Chats.Target(root: try PortablePath(anchor: .deck),
      destination: try PortablePath(anchor: .deck, segments: ["session-chats", "tab", "chat.json"]),
      revision: "fixture-revision", active: false, inertArchive: false)
    return .init(paths: paths, disposition: { _ in .required }, raw: { memory.receive($0) }, retain: { memory.keep($0) },
      target: { _ in target }, commit: { plan in
        let owner = AtomicOwner(active: activeAtCommit)
        let atomic = CloudArrivalPlacement(subject: "40000000-0000-4000-8000-000000000004", projection: plan.projection, owner: owner)
        _ = try await Chats.atomicPlace(plan, using: atomic)
      }, readBack: { plan in
        let bytes = try Data(contentsOf: root.appendingPathComponent("session-chats/tab/chat.json"))
        let hash = try plan.projection.normalizedHash(entry: plan.entry, read: self.read(bytes))
        return .init(normalizedSha256: hash, links: plan.record.identity)
      })
  }
  private struct AtomicOwner: ArrivalPlacementOwnerPort {
    let active: Bool
    func withExclusivePlacement(entry: ArrivalEntry, destination: URL,
                                operation: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
      guard !active else { throw Chats.Failure.ownerConflict }
      return try operation()
    }
    func verify(entry: ArrivalEntry, destination: URL) throws -> Bool {
      let value = try NativeRPCValue.parseJSON(Data(contentsOf: destination))
      return value["pid"].isNullish && value["queuedMessages"].isNullish
    }
  }

  private func replaceRanges(_ record: Chats.Record, _ ranges: [Chats.Range]) -> Chats.Record {
    .init(owner: record.owner, sourceId: record.sourceId, relative: record.relative, identity: record.identity,
      rawBytes: record.rawBytes, rawSha256: record.rawSha256, normalizedSha256: record.normalizedSha256, ranges: ranges,
      versionId: record.versionId, parents: record.parents, originDeviceId: record.originDeviceId, modifiedAt: record.modifiedAt, keyEpoch: record.keyEpoch)
  }
  private func whatsapp() throws -> Chats.WhatsAppHandoff {
    var record = WhatsAppAgentRecord(id: "fixture-whatsapp", name: "My agent", receiver: .session(id: "old-local", name: "Keep my name"),
      readerID: "old-device", creator: "user:fixture", offset: 1234, addedAt: 1, sending: false)
    record.keyID = "non-secret-fingerprint"
    record.cloudSessionID = conversation
    return .init(record: record)
  }
  private final class Scratch {
    let root: URL
    init() throws {
      root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).resolvingSymlinksInPath()
        .appendingPathComponent(".arrival-app-chat-fixture-" + UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
  }
  private actor WhatsAppOwner {
    var value: WhatsAppAgentRecord
    var moves = 0
    init(_ record: WhatsAppAgentRecord) { value = record }
    func merge(_ record: WhatsAppAgentRecord) -> WhatsAppAgentRecord {
      value = record
      return value
    }
    func arrived(_ cloud: String, _ local: String, _ name: String) {
      moves += 1
      value.receiver = .session(id: local, name: name)
      value.readerID = "fixture-device"
    }
    func read(_ id: String) -> WhatsAppAgentRecord { value }
  }
  private actor RemovalSink {
    var value: (Chats.Record, CloudDeleteIntent, Int64)?
    func save(_ record: Chats.Record, _ intent: CloudDeleteIntent, _ until: Int64) { value = (record, intent, until) }
  }
  private struct KeyPort: ArrivalUnlockPort {
    let key: Data
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
      guard storageClass == .brain, keyEpoch == 1 else { throw Chats.Failure.invalidRecord }
      return key
    }
  }
  private actor SealedParts: ArrivalReceivePartPort {
    let sealed: ArrivalSealedBundle
    let author: CloudPublicJWK
    init(sealed: ArrivalSealedBundle, author: CloudPublicJWK) {
      self.sealed = sealed
      self.author = author
    }
    func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
      guard bundleId == sealed.descriptor.bundleId else { throw Chats.Failure.invalidRange }
      return try .init(requestId: "50000000-0000-4000-8000-000000000005",
        descriptorHash: CloudArrivalWire.descriptorHash(sealed.descriptor), descriptor: sealed.descriptor, authorSignPublicJwk: author)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
      guard descriptor == sealed.descriptor, partNumber == 1 else { throw Chats.Failure.invalidRange }
      return sealed.ciphertext
    }
  }
  private final class Memory: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [String: Data] = [:]
    private var cache: [String: Data] = [:]
    private var outputs: [String: Data] = [:]
    private var bad = Set<String>()
    private var kept: [String] = []
    private var stores = 0
    private var fetches = 0
    private var placements = 0
    var commits: Int { lock.withLock { placements } }
    var retained: [String] { lock.withLock { kept } }
    var storeCount: Int { lock.withLock { stores } }
    var fetchCount: Int { lock.withLock { fetches } }
    func output(_ id: String) -> Data? { lock.withLock { outputs[id] } }
    func cached(_ record: Chats.Record) -> Data? { lock.withLock { cache[record.versionId] } }
    func keep(_ record: Chats.Record) { lock.withLock { kept.append(record.versionId) } }
    func corrupt(_ id: String) { lock.withLock { _ = bad.insert(id) } }
    func store(_ source: Chats.Source, version: String, raw: Chats.Raw, offset: Int64, length: Int, hash: String) throws -> ArrivalSlice {
      var bytes = Data()
      while bytes.count < length {
        let next = try raw.read(offset + Int64(bytes.count), min(BackendArrivalChatPaths.bufferBytes, length - bytes.count))
        guard !next.isEmpty else { throw Chats.Failure.invalidRange }
        bytes.append(next)
      }
      guard CloudSyncBytes.hash(bytes) == hash else { throw Chats.Failure.invalidRange }
      let bundle = UUID().uuidString.lowercased()
      lock.withLock {
        parts[bundle] = bytes
        stores += 1
      }
      return .init(bundleId: bundle, partNumber: 1, offset: .zero, length: try .init(Int64(length)), sha256: hash)
    }
    func receive(_ record: Chats.Record) -> Chats.ReceivePorts {
      .init(read: { position, count in
        self.lock.withLock {
          let bytes = self.cache[record.versionId] ?? Data()
          guard position >= 0, position < Int64(bytes.count) else { return Data() }
          return bytes.subdata(in: Int(position)..<min(bytes.count, Int(position) + count))
        }
      }, write: { position, bytes in
        self.lock.withLock {
          var cache = self.cache[record.versionId] ?? Data()
          let end = Int(position) + bytes.count
          if cache.count < end { cache.append(Data(count: end - cache.count)) }
          cache.replaceSubrange(Int(position)..<end, with: bytes)
          self.cache[record.versionId] = cache
        }
      }, fetch: { range in
        try self.lock.withLock {
          self.fetches += 1
          guard let bytes = self.parts[range.slice.bundleId] else { throw Chats.Failure.invalidRange }
          if self.bad.remove(range.slice.bundleId) != nil { return Data(repeating: 77, count: bytes.count) }
          return bytes
        }
      })
    }
    func commit(_ plan: Chats.Placement) throws {
      guard plan.target.revision == "fixture-revision" else { throw Chats.Failure.ownerConflict }
      var bytes = Data()
      try plan.projection.project(entry: plan.entry, original: plan.raw.read, write: { position, chunk in
        guard position == Int64(bytes.count) else { throw Chats.Failure.invalidRange }
        bytes.append(chunk)
      })
      lock.withLock {
        outputs[plan.record.identity.recordId] = bytes
        placements += 1
      }
    }
  }
}
