import Foundation
import CryptoKit
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("ArrivalProviderChatTests")
struct ArrivalProviderChatTests {
  typealias Chats = BackendArrivalChats
  typealias Paths = BackendArrivalChatPaths
  private let conversation = "10000000-0000-4000-8000-000000000001"
  private let device = "20000000-0000-4000-8000-000000000002"
  private let oldCwd = "/fixture/source/Project"

  private func workingDirectory() throws -> PortablePath {
    try .init(anchor: .project, projectId: "fixture-project", rootId: "fixture-root")
  }
  private func paths(home: String = "/fixture/source", cwd: String = "/fixture/source/Project") throws -> BackendArrivalPaths {
    try .init(anchors: [
      .init(identity: PortablePath(anchor: .home), localPath: home),
      .init(identity: workingDirectory(), localPath: cwd)
    ], inspect: { _ in .missing }, entries: { _ in [] })
  }
  private func claude(_ text: String = "Please keep /fixture/source/Project in this message") throws -> Data {
    try CloudWire.canonical(CloudValue(.object([
      .init("sessionId", .string(conversation)), .init("cwd", .string(oldCwd)), .init("type", .string("user")),
      .init("message", .object([.init("role", .string("user")), .init("content", .string(text))]))
    ]))) + Data([10])
  }
  private func codex() throws -> Data {
    let header = CloudValue(.object([.init("type", .string("session_meta")), .init("payload", .object([
      .init("id", .string(conversation)), .init("cwd", .string(oldCwd)), .init("timestamp", .string("2026-01-02T03:04:05Z"))
    ]))]))
    let message = CloudValue(.object([.init("type", .string("response_item")), .init("payload", .object([
      .init("role", .string("user")), .init("content", .array([.object([
        .init("type", .string("input_text")), .init("text", .string("Please retain " + oldCwd))
      ])]))
    ]))]))
    return try CloudWire.canonical(header) + Data([10]) + CloudWire.canonical(message) + Data([10])
  }
  private func gemini(bodyBytes: Int = 12) throws -> Data {
    try CloudWire.canonical(CloudValue(.object([
      .init("sessionId", .string(conversation)), .init("projectHash", .string(CloudSyncBytes.hash(Data(oldCwd.utf8)))),
      .init("startTime", .string("2026-01-02T03:04:05Z")),
      .init("messages", .array([.object([.init("type", .string("user")), .init("content", .string(String(repeating: "x", count: bodyBytes) + oldCwd))])]))
    ])))
  }
  private func read(_ bytes: Data) -> @Sendable (Int64, Int) throws -> Data {
    { offset, count in
      guard offset >= 0, count >= 0 else { throw Chats.Failure.invalidRange }
      guard offset < Int64(bytes.count) else { return Data() }
      let start = Int(offset)
      return bytes.subdata(in: start..<min(bytes.count, start + count))
    }
  }
  private func rewrite(_ bytes: Data, format: Paths.Format, receiver: BackendArrivalPaths) throws -> (Data, String) {
    let map = try Paths.pathMap(format: format, conversationId: conversation, workingDirectory: workingDirectory(),
      paths: paths(), read: read(bytes))
    var output = Data()
    try Paths.rewrite(format: format, conversationId: conversation, map: map, paths: receiver,
      read: read(bytes), write: { output.append($0) })
    let normalized = try Paths.rewrite(format: format, conversationId: conversation, map: map, paths: receiver,
      normalized: true, read: read(output), write: { _ in }).sha256
    return (output, normalized)
  }
  private func source(_ scratch: Scratch, bytes: Data, provider: CloudConversationProvider = .claude,
                      format: Paths.Format = .claudeJSONL, layout: String? = nil, sourceId: String = "fixture-source") async throws -> Chats.Source {
    let root = CloudConversationRoot(sourceID: sourceId, profileID: "default", provider: provider,
      directory: scratch.root, relativePrefix: provider == .claude ? "projects" : "sessions")
    let file = scratch.root.appendingPathComponent("raw-fixture")
    try bytes.write(to: file)
    let cursor = try CloudConversationEnumerator(roots: [root])
    let found = try #require(try await cursor.next())
    return .init(recordId: "fixture-chat", homeId: "fixture-home", file: found, conversationId: conversation,
      workingDirectory: try workingDirectory(), format: format, layout: layout ?? conversation + ".jsonl", links: ["session-row-fixture"], name: "Fixture kept title")
  }
  private func capture(_ source: Chats.Source, _ memory: Memory, previous: [Chats.Record] = [],
                       complete: Bool = true, disposition: Chats.CaptureDisposition = .active,
                       unchanged: Bool = true) async throws -> Chats.Snapshot {
    let sourcePaths = try paths()
    return try await Chats.capture(previous: previous, by: device, keyEpoch: 1, ports: .init(paths: sourcePaths,
      inventory: { .init(sources: [source], complete: complete) }, disposition: { _ in disposition },
      open: { input in
        let raw = try Chats.open(input)
        return .init(length: raw.length, read: raw.read, unchanged: { try unchanged && raw.unchanged() })
      }, store: { input, version, raw, offset, length, hash in
        try memory.store(input, version: version, raw: raw, offset: offset, length: length, hash: hash)
      }))
  }

  @Test func claudeResumeLookupFindsOldConversationAtNewEncodedProjectPath() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let raw = try claude()
    let newCwd = scratch.root.appendingPathComponent("new/Riley's اُردُو project").path
    let home = scratch.root.appendingPathComponent("receiver")
    try FileManager.default.createDirectory(atPath: newCwd, withIntermediateDirectories: true)
    let receiver = try paths(home: home.path, cwd: newCwd)
    let mapped = try rewrite(raw, format: .claudeJSONL, receiver: receiver)
    let portable = try Paths.destination(provider: .claude, format: .claudeJSONL, layout: conversation + ".jsonl",
      conversationId: conversation, workingDirectory: workingDirectory(), home: PortablePath(anchor: .home), paths: receiver)
    let file = URL(fileURLWithPath: try receiver.project(portable))
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try mapped.0.write(to: file)
    let found = try NativeTranscriptPaths.newest(newCwd,
      scope: .init(configDirectory: home.path, projectFolders: [newCwd]))
    #expect(found?.sessionID == conversation)
    #expect(found?.path == file.path)
    #expect(file.deletingLastPathComponent().lastPathComponent == NativeTranscriptPaths.encodeProjectPath(newCwd))
    let tree = try CloudWire.decode(CloudValue.self, from: mapped.0).raw
    #expect(tree["cwd"].string == newCwd)
    #expect(tree["message"]["content"].string == "Please keep " + oldCwd + " in this message")
  }

  @Test func codexResumeLookupUsesProjectedSessionMetadataAndKeepsMessages() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let raw = try codex()
    let newCwd = scratch.root.appendingPathComponent("new/Project with spaces").path
    let home = scratch.root.appendingPathComponent("receiver")
    try FileManager.default.createDirectory(atPath: newCwd, withIntermediateDirectories: true)
    let receiver = try paths(home: home.path, cwd: newCwd)
    let mapped = try rewrite(raw, format: .codexJSONL, receiver: receiver)
    let layout = "sessions/2026/01/02/rollout-2026-01-02T03-04-05-" + conversation + ".jsonl"
    let portable = try Paths.destination(provider: .codex, format: .codexJSONL, layout: layout,
      conversationId: conversation, workingDirectory: workingDirectory(), home: PortablePath(anchor: .home), paths: receiver)
    let file = URL(fileURLWithPath: try receiver.project(portable))
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try mapped.0.write(to: file)
    let found = try BackendSessionSwitchCodexCarry.find(home: home.path, cwd: newCwd, startedAt: 0,
      knownID: conversation, now: Date(timeIntervalSince1970: 1_800_000_000))
    #expect(found?.id == conversation)
    #expect(found?.file == file)
    #expect(Data(raw.split(separator: 10)[1]) == Data(mapped.0.split(separator: 10)[1]))
  }

  @Test func geminiResumeLookupUsesNewProjectHashAndKeepsMessageText() throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let raw = try gemini()
    let newCwd = scratch.root.appendingPathComponent("new/Project").path
    let home = scratch.root.appendingPathComponent("receiver")
    try FileManager.default.createDirectory(atPath: newCwd, withIntermediateDirectories: true)
    let receiver = try paths(home: home.path, cwd: newCwd)
    let mapped = try rewrite(raw, format: .geminiJSON, receiver: receiver)
    let runtime = try PortablePath(anchor: .home, segments: [".gemini", "tmp"])
    let portable = try Paths.destination(provider: .gemini, format: .geminiJSON, layout: "chats/session-fixture.json",
      conversationId: conversation, workingDirectory: workingDirectory(), home: runtime, paths: receiver)
    let file = URL(fileURLWithPath: try receiver.project(portable))
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try mapped.0.write(to: file)
    let found = try BackendTaskAgentTranscripts.target(provider: "gemini", configDirectory: home.path,
      cwd: newCwd, createdAt: 0, knownID: conversation)
    #expect(found?.path == file.path)
    let before = try CloudWire.decode(CloudValue.self, from: raw).raw
    let after = try CloudWire.decode(CloudValue.self, from: mapped.0).raw
    #expect(before["messages"] == after["messages"])
    #expect(after["projectHash"].string == CloudSyncBytes.hash(Data(newCwd.utf8)))
  }

  @Test func messageAndToolJSONBytesRemainExactlyUnchangedIncludingEscapes() throws {
    let raw = Data(("{\"sessionId\":\"" + conversation + "\", \"cwd\":\"" + oldCwd +
      "\", \"message\":{\"cwd\":\"" + oldCwd + "\",\"content\":\"literal \\u002f path and \\\"quoted\\\"\"},\"tool\": {\"projectHash\":\"opaque\"}}\n").utf8)
    let mapped = try rewrite(raw, format: .claudeJSONL, receiver: paths(home: "/fixture/dest", cwd: "/fixture/dest/New"))
    let marker = Data(", \"message\":".utf8)
    let rawTail = try #require(raw.range(of: marker)).lowerBound
    let mappedTail = try #require(mapped.0.range(of: marker)).lowerBound
    #expect(raw.subdata(in: rawTail..<raw.count) == mapped.0.subdata(in: mappedTail..<mapped.0.count))
  }

  @Test func geminiHugeSingleJSONMessageUsesBoundedReadsAndPortableEquivalence() throws {
    let raw = try gemini(bodyBytes: CloudWire.maximumPlainChunkBytes + Paths.bufferBytes + 1)
    let meter = Meter()
    let input = read(raw)
    let bounded: @Sendable (Int64, Int) throws -> Data = { offset, count in meter.note(count)
      return try input(offset, count) }
    let map = try Paths.pathMap(format: .geminiJSON, conversationId: conversation, workingDirectory: workingDirectory(), paths: paths(), read: bounded)
    let sourceHash = try Paths.rewrite(format: .geminiJSON, conversationId: conversation, map: map,
      paths: paths(), normalized: true, read: bounded, write: { _ in }).sha256
    var output = Data()
    let receiver = try paths(home: "/fixture/dest", cwd: "/fixture/dest/New")
    try Paths.rewrite(format: .geminiJSON, conversationId: conversation, map: map, paths: receiver,
      read: bounded, write: { output.append($0) })
    let destinationHash = try Paths.rewrite(format: .geminiJSON, conversationId: conversation, map: map,
      paths: receiver, normalized: true, read: read(output), write: { _ in }).sha256
    #expect(sourceHash == destinationHash)
    #expect(meter.maximum <= Paths.bufferBytes)
    #expect(output.count > CloudWire.maximumPlainChunkBytes)
    #expect(output.contains(Data(oldCwd.utf8)))
  }

  @Test func logical18GBStreamSpansEveryRangeWithoutMaterializingTheFile() async throws {
    let length: Int64 = 18 * 1_024 * 1_024 * 1_024
    let meter = Meter()
    let stream = Chats.stream(length: length, read: { offset, maximum in
      meter.note(maximum)
      guard offset >= 0, offset <= length else { throw Chats.Failure.invalidRange }
      return Data(repeating: 0x61, count: min(maximum, Int(length - offset)))
    })
    #expect(meter.calls == 0)
    var offset: Int64 = 0
    var ranges = 0
    for try await part in stream {
      #expect(part.offset == offset)
      #expect(part.length <= CloudArrivalBundle.maximumFileSliceBytes)
      #expect(try part.read(0, Int.max).count <= Paths.bufferBytes)
      #expect(try part.read(Int64(part.length) - 1, 1) == Data([0x61]))
      offset += Int64(part.length)
      ranges += 1
    }
    #expect(offset == length)
    #expect(ranges > 288)
    #expect(meter.maximum <= Paths.bufferBytes)
    #expect(meter.calls == ranges * 2)
    // This proves range planning + bounded boundary reads, not a physical 18 GB transfer/hash.
  }

  @Test func sevenInactiveProfileHomesAndDefaultAreAllCapturedWithoutAuthenticationFiles() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    var profiles: [BackendAccountProfile] = []
    var homes: [BackendCloudConversationHome] = []
    let raw = try claude()
    for index in 0...7 {
      let home = scratch.root.appendingPathComponent("home-" + String(index))
      let file = home.appendingPathComponent("projects/old-encoding/" + conversation + ".jsonl")
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try raw.write(to: file)
      try Data("synthetic rotating authentication must not be exported".utf8).write(to: home.appendingPathComponent("auth.json"))
      if index == 0 { homes.append(.init(homeID: "default", profileID: "default", provider: .claude, directory: home)) }
      else {
        profiles.append(.init(id: "profile-" + String(index), name: "Fixture " + String(index), provider: "claude", configDir: home.path,
          system: false, color: "--accent", createdAt: 1, lastUsedAt: nil, loginStore: nil, keptSlots: nil))
      }
    }
    #expect(BackendCloudConversationHomes.profileHomes(profiles).count == 7)
    var keys = BackendCloudConversationHomeKeyTable()
    let roots = try BackendCloudConversationHomes.arrivalRoots(defaultHomes: homes, profiles: profiles, additionalHomes: [], keys: &keys)
    let allHomes = homes + BackendCloudConversationHomes.profileHomes(profiles)
    let cwd = try workingDirectory()
    let id = conversation
    let inventory = try await BackendCloudConversationHomes.arrivalInventory(.init(homes: allHomes, roots: roots, blockedSources: []),
      admission: { _ in .active }, resolve: { file, _ in try BackendCloudConversationHomes.arrivalSource(file: file, homeId: "fixture:" + file.root.profileID, conversationId: id, workingDirectory: cwd) })
    #expect(inventory.complete)
    #expect(inventory.sources.count == 8)
    #expect(Set(inventory.sources.map(\.recordId)).count == 8)
    #expect(!inventory.sources.contains { $0.layout.contains("auth.json") })
    let memory = Memory()
    let snapshot = try await Chats.capture(previous: [], by: device, keyEpoch: 1,
      ports: .init(paths: paths(), inventory: { inventory }, disposition: { _ in .active },
        store: { input, version, raw, offset, length, hash in try memory.store(input, version: version, raw: raw, offset: offset, length: length, hash: hash) }))
    #expect(snapshot.complete)
    #expect(snapshot.records.count == 8)
    #expect(Set(snapshot.records.flatMap(\.profileIds)).count == 8)
  }

  @Test func homeMoveKeepsSourceIdentityAndSharedPhysicalHomeKeepsAliases() throws {
    var keys = BackendCloudConversationHomeKeyTable()
    let before = try BackendCloudConversationHomes.roots([
      .init(homeID: "profile:p", profileID: "p", provider: .claude, directory: URL(fileURLWithPath: "/fixture/old"))
    ], keys: &keys)
    let moved = try BackendCloudConversationHomes.roots([
      .init(homeID: "profile:p", profileID: "p", provider: .claude, directory: URL(fileURLWithPath: "/fixture/new")),
      .init(homeID: "profile:alias", profileID: "alias", provider: .claude, directory: URL(fileURLWithPath: "/fixture/new"))
    ], keys: &keys)
    #expect(before.map(\.sourceID).sorted() == moved.map(\.sourceID).sorted())
    #expect(moved.allSatisfy { Set($0.profileIDs) == ["p", "alias"] })
  }

  @Test func appendingReusesTheWholeOldPrefixAndSealsOnlyNewSuffix() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let firstBytes = try claude("first")
    let first = try await capture(source(scratch, bytes: firstBytes), memory)
    let old = try #require(first.records.first)
    let before = memory.storedOffsets.count
    let nextBytes = try firstBytes + claude("second")
    let next = try await capture(source(scratch, bytes: nextBytes), memory, previous: first.records)
    let record = try #require(next.records.first)
    #expect(next.complete)
    #expect(next.records.count == 1)
    #expect(record.appendOffset == old.byteLength)
    #expect(record.prefixHash == old.rawSha256)
    #expect(record.parents == [old.versionId])
    #expect(record.ranges.first == old.ranges.first)
    #expect(Array(memory.storedOffsets.dropFirst(before)) == [old.byteLength])
    #expect(record.links == ["session-row-fixture"])
    #expect(record.name == "Fixture kept title")
    #expect(record.byteLength == Int64(nextBytes.count))
  }

  @Test func divergentTailsAreBothKeptAndNeitherIsTruncated() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let firstBytes = try claude("prefix") + claude("left tail")
    let first = try await capture(source(scratch, bytes: firstBytes), memory)
    let secondBytes = try claude("prefix") + claude("right tail")
    let second = try await capture(source(scratch, bytes: secondBytes), memory, previous: first.records)
    #expect(second.complete)
    #expect(second.records.count == 2)
    #expect(Set(second.records.map(\.rawSha256)) == [CloudSyncBytes.hash(firstBytes), CloudSyncBytes.hash(secondBytes)])
    #expect(second.records.allSatisfy { $0.parents.isEmpty && $0.appendOffset == 0 })
    #expect(second.records.contains { $0 == first.records[0] })
    for record in second.records {
      let result = try await Chats.receive(record, ports: memory.receive(record))
      #expect(result.verified)
      #expect(memory.cached(record) == (record.rawSha256 == CloudSyncBytes.hash(firstBytes) ? firstBytes : secondBytes))
    }
  }

  @Test func shorterSourceRetainsTheLongHeadRatherThanTruncatingIt() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let short = try claude("prefix")
    let long = try short + claude("new tail")
    let first = try await capture(source(scratch, bytes: long), memory)
    let next = try await capture(source(scratch, bytes: short), memory, previous: first.records)
    #expect(next.records.count == 2)
    #expect(next.records.contains(first.records[0]))
    #expect(next.records.map(\.byteLength).max() == Int64(long.count))
  }

  @Test func corruptSuffixRetriesOnlyThatSuffixAndLeavesTheVerifiedPrefixUntouched() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let prefix = try claude("prefix")
    let first = try await capture(source(scratch, bytes: prefix), memory)
    let next = try await capture(source(scratch, bytes: prefix + claude("suffix")), memory, previous: first.records)
    let record = try #require(next.records.first)
    #expect(record.ranges.count == 2)
    let suffix = try #require(record.ranges.last)
    memory.prime(record, bytes: prefix)
    memory.corruptOnce(suffix.slice.bundleId)
    let failed = try await Chats.receive(record, ports: memory.receive(record))
    #expect(!failed.verified)
    #expect(failed.retryParts == [.init(bundleId: suffix.slice.bundleId, partNumber: suffix.slice.partNumber)])
    #expect(memory.fetches == [suffix.slice.bundleId])
    #expect(memory.cached(record) == prefix)
    let retried = try await Chats.receive(record, ports: memory.receive(record))
    #expect(retried.verified)
    #expect(retried.retryParts.isEmpty)
    #expect(memory.fetches == [suffix.slice.bundleId, suffix.slice.bundleId])
    #expect(memory.cached(record) == (try prefix + claude("suffix")))
  }

  @Test func localDeleteAndSyncOffReadNoBytesAndPreservePublishedHeads() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let input = try await source(scratch, bytes: claude())
    let first = try await capture(input, memory)
    let initial = memory.storedOffsets.count
    let next = try await capture(input, memory, previous: first.records, disposition: .keepPublished, unchanged: false)
    #expect(next.records == first.records)
    #expect(next.complete)
    #expect(memory.storedOffsets.count == initial)
    let receiver = try placePorts(memory, disposition: .syncOff)
    if case .intentionallyAbsent(let reason) = try await Chats.place(first.records[0], ports: receiver) {
      #expect(reason == .syncOff)
    } else { Issue.record("Suppressed copy was placed") }
    #expect(memory.fetches.isEmpty)
    #expect(memory.commits == 0)
  }

  @Test func missingInventoryPreservesCloudHistoryAndCannotBecomeDeleteIntent() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let first = try await capture(source(scratch, bytes: claude()), memory)
    let next = try await Chats.capture(previous: first.records, by: device, keyEpoch: 1,
      ports: .init(paths: paths(), inventory: { .init(sources: [], complete: false) }, disposition: { _ in .active },
        store: { _, _, _, _, _, _ in throw Chats.Failure.incompleteInventory }))
    #expect(!next.complete)
    #expect(next.records == first.records)
    #expect(try next.records[0].entry().removed == nil)
  }

  @Test func changedSourceIsWaitingAndDoesNotReplacePublishedHistory() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let input = try await source(scratch, bytes: claude())
    let first = try await capture(input, memory)
    let next = try await capture(input, memory, previous: first.records, unchanged: false)
    #expect(!next.complete)
    #expect(next.waiting == [input.recordId])
    #expect(next.records == first.records)
  }

  @Test func identicalCaptureKeepsOriginalRevisionAndNeverReseals() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let input = try await source(scratch, bytes: claude())
    let first = try await capture(input, memory)
    let count = memory.storedOffsets.count
    let next = try await capture(input, memory, previous: first.records)
    #expect(next.records == first.records)
    #expect(memory.storedOffsets.count == count)
  }

  @Test func placeVerifiesPortableContentAndUsesPrivateNativeHomeForDivergentTail() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let left = try await capture(source(scratch, bytes: claude("left")), memory)
    let right = try await capture(source(scratch, bytes: claude("right")), memory)
    let result = try await Chats.place(right.records[0], ports: placePorts(memory, local: left.records[0]))
    if case .verified(let destination, let branched) = result {
      #expect(branched)
      #expect(destination.segments.starts(with: ["private-branch"]))
    } else { Issue.record("Divergent branch did not verify") }
    #expect(memory.commits == 1)
    #expect(memory.retained.contains(right.records[0].versionId))
    #expect(memory.outputs.keys.allSatisfy { $0.contains("private-branch") })
  }

  @Test func ownerReadBackFailureNeverClaimsArrived() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let snapshot = try await capture(source(scratch, bytes: claude()), memory)
    do {
      _ = try await Chats.place(snapshot.records[0], ports: placePorts(memory, verified: false))
      Issue.record("Unverified provider placement was acknowledged")
    } catch { #expect(error as? Chats.Failure == .ownerVerification) }
  }

  @Test func explicitRemovalCarriesScopeActorSessionAndGroupToExistingManualOwner() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let snapshot = try await capture(source(scratch, bytes: claude()), memory)
    let record = snapshot.records[0]
    let group = "30000000-0000-4000-8000-000000000003"
    let intent = CloudDeleteIntent(place: record.recordId, scope: .cloud, by: .ai, mac: device,
      session: "session-row-fixture", agent: "Fixture agent", at: 500, group: group)
    let removal = try BackendArrivalRecords.sealedRemoval(intent, kind: "chats")
    let entry = try record.entry(removed: removal)
    let sink = RemovalSink()
    try await Chats.remove(entry, committedAt: 600, ports: .init(apply: { record, intent, until in
      await sink.apply(record.recordId, intent, until)
    }))
    let received = await sink.value
    #expect(received?.0 == record.recordId)
    #expect(received?.1 == intent)
    #expect(received?.2 == 600 + CloudBinGroup.retentionMilliseconds)
    // There is intentionally no Bin enumeration/read/restore port in the AI-facing adapter.
  }

  @Test func opaqueProjectLogHistoryIsCarriedByteForByte() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let bytes = Data("project-owned log, not a runtime cache\n".utf8)
    let snapshot = try await capture(source(scratch, bytes: bytes, format: .opaque,
      layout: conversation + "/tool-results/outputs.log"), memory)
    let record = try #require(snapshot.records.first)
    #expect(snapshot.complete)
    #expect(record.rawSha256 == record.normalizedSha256)
    #expect(record.rawSha256 == CloudSyncBytes.hash(bytes))
    #expect(try await Chats.receive(record, ports: memory.receive(record)).verified)
    #expect(memory.cached(record) == bytes)
  }

  @Test func unsafeLayoutAndSymlinkParentAreRetainedRatherThanWritten() throws {
    let receiver = try paths(home: "/fixture/dest", cwd: "/fixture/dest/Project")
    #expect(throws: Paths.Failure.invalidLayout) {
      try Paths.destination(provider: .claude, format: .claudeJSONL, layout: "../auth.json", conversationId: conversation,
        workingDirectory: workingDirectory(), home: PortablePath(anchor: .home), paths: receiver)
    }
    let unsafe = try BackendArrivalPaths(anchors: [
      .init(identity: workingDirectory(), localPath: "/fixture/linked/Project"),
      .init(identity: PortablePath(anchor: .home), localPath: "/fixture/dest")
    ], inspect: { path in path == "/fixture/linked" ? .symbolicLink : .ordinary }, entries: { _ in [] })
    #expect(throws: ArrivalPathFailure.unsafeParent) {
      try Paths.destination(provider: .claude, format: .claudeJSONL, layout: conversation + ".jsonl", conversationId: conversation,
        workingDirectory: workingDirectory(), home: PortablePath(anchor: .home), paths: unsafe)
    }
  }

  @Test func providerMetadataIdentityMismatchIsRefusedWithoutTouchingMessageContent() throws {
    let raw = try claude()
    #expect(throws: Paths.Failure.unsupportedMetadata) {
      try Paths.pathMap(format: .claudeJSONL, conversationId: "somebody-else", workingDirectory: workingDirectory(), paths: paths(), read: read(raw))
    }
  }

  @Test func claudeSessionIndexMapsNativePathsWithoutReserializingItsTitle() throws {
    let raw = Data(("{\"version\":1,\"originalPath\":\"" + oldCwd + "\",\"entries\":[{" +
      "\"sessionId\":\"" + conversation + "\",\"fullPath\":\"/fixture/source/.claude/projects/old/" + conversation +
      ".jsonl\",\"projectPath\":\"" + oldCwd + "\",\"firstPrompt\":\"keep /fixture/source/Project\"}]}" ).utf8)
    let map = try Paths.pathMap(format: .claudeIndexJSON, conversationId: "index", workingDirectory: workingDirectory(),
      paths: paths(), read: read(raw))
    let receiver = try paths(home: "/fixture/dest", cwd: "/fixture/dest/New Project")
    var output = Data()
    try Paths.rewrite(format: .claudeIndexJSON, conversationId: "index", map: map, paths: receiver,
      providerHome: "/fixture/dest/provider-home", read: read(raw), write: { output.append($0) })
    let tree = try CloudWire.decode(CloudValue.self, from: output).raw
    #expect(tree["entries"].elements?.first?["fullPath"].string == "/fixture/dest/provider-home/projects/" +
      NativeTranscriptPaths.encodeProjectPath("/fixture/dest/New Project") + "/" + conversation + ".jsonl")
    #expect(tree["entries"].elements?.first?["projectPath"].string == "/fixture/dest/New Project")
    #expect(tree["entries"].elements?.first?["firstPrompt"].string == "keep /fixture/source/Project")
    let expected = try Paths.rewrite(format: .claudeIndexJSON, conversationId: "index", map: map,
      paths: paths(), normalized: true, read: read(raw), write: { _ in })
    let checked = try Paths.rewrite(format: .claudeIndexJSON, conversationId: "index", map: map,
      paths: receiver, normalized: true, read: read(output), write: { _ in })
    #expect(expected.sha256 == checked.sha256)
  }

  @Test func providerGlobalHistoryMapsOnlyItsDeclaredProjectField() throws {
    let raw = Data(("{\"sessionId\":\"any-history-row\",\"project\":\"" + oldCwd +
      "\",\"display\":\"keep " + oldCwd + "\"}\n").utf8)
    let receiver = try paths(home: "/fixture/dest", cwd: "/fixture/dest/New")
    let mapped = try rewrite(raw, format: .claudeHistoryJSONL, receiver: receiver)
    let tree = try CloudWire.decode(CloudValue.self, from: mapped.0).raw
    #expect(tree["project"].string == "/fixture/dest/New")
    #expect(tree["display"].string == "keep " + oldCwd)
    let file = try Paths.destination(provider: .claude, format: .claudeHistoryJSONL, layout: "history.jsonl",
      conversationId: "history", workingDirectory: workingDirectory(), home: PortablePath(anchor: .home), paths: receiver)
    #expect(file.segments == ["history.jsonl"])
  }

  @Test func archivedCodexLayoutUsesSessionMetadataDateRatherThanFilenameDate() throws {
    let name = "rollout-2001-09-09T01-46-40-" + conversation + ".jsonl"
    let layout = try Paths.codexArchiveLayout(fileName: name, conversationId: conversation, startedAt: 1_767_323_045_000)
    #expect(layout == "sessions/2026/01/02/" + name)
    #expect(throws: Paths.Failure.invalidLayout) {
      try Paths.codexArchiveLayout(fileName: "../" + name, conversationId: conversation, startedAt: 0)
    }
  }

  @Test func payloadByteCountersAreDecimalStringsAndEntryDecodesWithoutChangingRawText() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let bytes = try claude()
    let snapshot = try await capture(source(scratch, bytes: bytes), memory)
    let record = try #require(snapshot.records.first)
    let entry = try record.entry()
    #expect(entry.payload.raw["byteLength"].string == String(bytes.count))
    #expect(entry.payload.raw["appendOffset"].string == "0")
    #expect(entry.payload.raw["ranges"].elements?.first?["length"].string == String(bytes.count))
    #expect(entry.payload.raw["ranges"].elements?.first?["offset"].string == "0")
    #expect(try Chats.decode(entry) == record)
    #expect(entry.rawBytes.value == Int64(bytes.count))
    #expect(entry.rawSha256 == CloudSyncBytes.hash(bytes))
  }

  @Test func sourceIdentitySurvivesRefileAndProjectPathChange() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let raw = try claude()
    var records: [Chats.Source] = []
    for index in 0...1 {
      let directory = scratch.root.appendingPathComponent("store-" + String(index))
      let file = directory.appendingPathComponent("encoded-" + String(index) + "/" + conversation + ".jsonl")
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try raw.write(to: file)
      let root = CloudConversationRoot(sourceID: "source-" + String(index), profileID: "profile", provider: .claude,
        directory: directory, relativePrefix: "projects")
      let cursor = try CloudConversationEnumerator(roots: [root])
      let found = try #require(try await cursor.next())
      records.append(try BackendCloudConversationHomes.arrivalSource(file: found, homeId: "stable-home", conversationId: conversation,
        workingDirectory: workingDirectory()))
    }
    #expect(records[0].recordId == records[1].recordId)
    #expect(records[0].sourceId != records[1].sourceId)
    #expect(records[0].layout == conversation + ".jsonl")
  }

  @Test func enumeratedEmptyRootIsExplicitZeroAndMissingRootStaysUnknown() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let root = CloudConversationRoot(sourceID: "fixture-empty", profileID: "default", provider: .claude,
      directory: scratch.root, relativePrefix: "projects")
    let complete = try await BackendCloudConversationHomes.arrivalInventory(.init(homes: [], roots: [root], blockedSources: []),
      admission: { _ in .active }, resolve: { _, _ in throw Chats.Failure.invalidRecord })
    #expect(complete.complete)
    #expect(complete.sources.isEmpty)
    let absent = CloudConversationRoot(sourceID: "fixture-missing", profileID: "default", provider: .claude,
      directory: scratch.root.appendingPathComponent("absent"), relativePrefix: "projects")
    let incomplete = try await BackendCloudConversationHomes.arrivalInventory(.init(homes: [], roots: [absent], blockedSources: []),
      admission: { _ in .active }, resolve: { _, _ in throw Chats.Failure.invalidRecord })
    #expect(!incomplete.complete)
    #expect(incomplete.sources.isEmpty)
  }

  @Test func providerAuthenticationFileIsRefusedBeforeAnyReadOrSeal() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    try Data("synthetic authentication, never a real token".utf8).write(to: scratch.root.appendingPathComponent("auth.json"))
    let root = CloudConversationRoot(sourceID: "fixture-auth-root", profileID: "default", provider: .codex,
      directory: scratch.root, singleFile: "auth.json")
    let cursor = try CloudConversationEnumerator(roots: [root])
    let file = try #require(try await cursor.next())
    let source = Chats.Source(recordId: "fixture-auth", homeId: "fixture-home", file: file, conversationId: conversation,
      workingDirectory: try workingDirectory(), format: .opaque, layout: "sessions/history.json")
    let memory = Memory()
    let snapshot = try await Chats.capture(previous: [], by: device, keyEpoch: 1,
      ports: .init(paths: paths(), inventory: { .init(sources: [source], complete: true) }, disposition: { _ in .active },
        open: { _ in
          Issue.record("Authentication was read")
          throw Chats.Failure.invalidRecord
        }, store: { _, _, _, _, _, _ in
          Issue.record("Authentication was sealed")
          throw Chats.Failure.invalidRecord
        }))
    #expect(!snapshot.complete)
    #expect(snapshot.records.isEmpty)
    #expect(snapshot.waiting == [source.recordId])
    #expect(memory.storedOffsets.isEmpty)
  }

  @Test func immutablePrefixUsesOriginalManifestVersionThroughSharedCryptoPorts() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let account = "40000000-0000-4000-8000-000000000004"
    let author = device
    let signing = P256.Signing.PrivateKey()
    let publicKey = try CloudSecretsCrypto.publicJWK(signing.publicKey.x963Representation)
    let key = Data(repeating: 0x71, count: 32)
    let parts = SealedParts(author: publicKey)
    let sourcePaths = try paths()
    let store: @Sendable (Chats.Source, String, Chats.Raw, Int64, Int, String) async throws -> ArrivalSlice = { source, version, raw, offset, length, hash in
      let context = ArrivalBundleContext(subject: account, projectId: source.workingDirectory.projectId,
        kind: "chats", storageClass: .brain, keyEpoch: 1, createdBy: author, createdAt: 1)
      let manifest = ArrivalManifestSlice(entryId: source.recordId, versionId: version,
        fileOffset: try .init(offset), partOffset: .zero, length: try .init(Int64(length)), sha256: hash)
      let bundle = try await CloudArrivalBundle(context: context).seal(manifest: [manifest], rootKey: key,
        signer: { CloudSecretsCrypto.encode(try signing.signature(for: $0).rawRepresentation) },
        read: { position, count in try raw.read(offset + position, count) })
      await parts.add(bundle)
      return .init(bundleId: bundle.descriptor.bundleId, partNumber: 1, offset: .zero, length: manifest.length, sha256: hash)
    }
    let prefix = try claude("prefix")
    let firstSource = try await source(scratch, bytes: prefix)
    let first = try await Chats.capture(previous: [], by: device, keyEpoch: 1,
      ports: .init(paths: sourcePaths, inventory: { .init(sources: [firstSource], complete: true) }, disposition: { _ in .active }, store: store))
    let nextSource = try await source(scratch, bytes: prefix + claude("tail"))
    let next = try await Chats.capture(previous: first.records, by: device, keyEpoch: 1,
      ports: .init(paths: sourcePaths, inventory: { .init(sources: [nextSource], complete: true) }, disposition: { _ in .active }, store: store))
    let record = try #require(next.records.first)
    let range = try #require(record.ranges.first)
    #expect(range.sourceVersionId == first.records[0].versionId)
    #expect(range.sourceVersionId != record.versionId)
    let bytes = try await Chats.download(record: record, range: range, subject: account, parts: parts, unlock: KeyPort(key: key))
    #expect(bytes == prefix)
    #expect(await parts.count == 2)
    var tree = try CloudWire.decode(CloudValue.self, from: CloudWire.canonical(record)).raw
    var ranges = try #require(tree["ranges"].elements)
    ranges[0] = ranges[0].setting("sourceVersionId", .string(record.versionId))
    tree = tree.setting("ranges", .array(ranges))
    let wrong = try CloudWire.decode(Chats.Record.self, from: CloudWire.canonical(CloudValue(tree)))
    do {
      _ = try await Chats.download(record: wrong, range: wrong.ranges[0], subject: account, parts: parts, unlock: KeyPort(key: key))
      Issue.record("A range was accepted under the wrong immutable manifest version")
    } catch { #expect(error as? Chats.Failure == .invalidRange) }
  }

  @Test func markedSourceIsNotReadByDisplayHintsOrIdentityResolver() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let file = scratch.root.appendingPathComponent("projects/encoding/" + conversation + ".jsonl")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("synthetic marked file; should remain unread".utf8).write(to: file)
    let home = BackendCloudConversationHome(homeID: "fixture-home", profileID: "default", provider: .claude, directory: scratch.root)
    let roots = try BackendCloudConversationHomes.roots([home])
    let inventory = try await BackendCloudConversationHomes.arrivalInventory(.init(homes: [home], roots: roots, blockedSources: []),
      admission: { _ in .keepPublished }, resolve: { _, _ in
        Issue.record("A marked source was resolved/read")
        throw Chats.Failure.invalidRecord
      })
    #expect(inventory.complete)
    #expect(inventory.sources.isEmpty)
  }

  @Test func removedEntryCannotBeDecodedAsAnActivePlaceableConversation() async throws {
    let scratch = try Scratch()
    defer { scratch.remove() }
    let memory = Memory()
    let snapshot = try await capture(source(scratch, bytes: claude()), memory)
    let record = try #require(snapshot.records.first)
    let intent = CloudDeleteIntent(place: record.recordId, scope: .everywhere, by: .person, mac: device,
      at: 100, group: "60000000-0000-4000-8000-000000000006")
    let removed = try record.entry(removed: BackendArrivalRecords.sealedRemoval(intent, kind: "chats"))
    #expect(throws: Chats.Failure.invalidRecord) { try Chats.decode(removed) }
    #expect(try Chats.decode(record.entry()) == record)
  }

  @Test func twoNativeFilesForOneConversationKeepBothTailsInOneCaptureCut() async throws {
    let firstScratch = try Scratch()
    let secondScratch = try Scratch()
    defer {
      firstScratch.remove()
      secondScratch.remove()
    }
    let left = try claude("left tail")
    let right = try claude("right tail")
    let live = try await source(firstScratch, bytes: left, sourceId: "fixture-live-source")
    let archived = try await source(secondScratch, bytes: right, sourceId: "fixture-archived-source")
    let memory = Memory()
    let snapshot = try await Chats.capture(previous: [], by: device, keyEpoch: 1,
      ports: .init(paths: paths(), inventory: { .init(sources: [live, archived], complete: true) }, disposition: { _ in .active },
        store: { source, version, raw, offset, length, hash in
          try memory.store(source, version: version, raw: raw, offset: offset, length: length, hash: hash)
        }))
    #expect(snapshot.complete)
    #expect(snapshot.records.count == 2)
    #expect(Set(snapshot.records.map(\.rawSha256)) == [CloudSyncBytes.hash(left), CloudSyncBytes.hash(right)])
    #expect(Set(snapshot.records.map(\.recordId)).count == 1)
  }

  private func placePorts(_ memory: Memory, local: Chats.Record? = nil,
                          disposition: ArrivalLocalDisposition = .required, verified: Bool = true) throws -> Chats.PlacePorts {
    let receiver = try paths(home: "/fixture/dest", cwd: "/fixture/dest/Project")
    return .init(paths: receiver, disposition: { _ in disposition }, target: { _ in
      .init(home: try PortablePath(anchor: .home, segments: ["provider-home"]),
        branchHome: try PortablePath(anchor: .home, segments: ["private-branch"]), localHead: local, revision: "fixture-revision")
    }, raw: { memory.receive($0) }, retain: { memory.retain($0.versionId) }, commit: { try memory.commit($0) }, readBack: { plan in
      let bytes = try #require(memory.outputs[plan.destination.template])
      let input: @Sendable (Int64, Int) throws -> Data = { offset, count in
        guard offset < Int64(bytes.count) else { return Data() }
        return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
      }
      return .init(normalizedSha256: try plan.projection.normalizedHash(entry: plan.entry, read: input), resumeFound: verified)
    })
  }

  private final class Scratch {
    let root: URL
    init() throws {
      let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      root = package.resolvingSymlinksInPath().appendingPathComponent(".arrival-provider-chat-" + UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    func remove() {
      do { try FileManager.default.removeItem(at: root) }
      catch { Issue.record("Could not remove this test's synthetic scratch data") }
    }
  }
  private final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var maxCount = 0
    private var count = 0
    func note(_ value: Int) {
      lock.withLock {
        maxCount = max(maxCount, value)
        count += 1
      }
    }
    var maximum: Int { lock.withLock { maxCount } }
    var calls: Int { lock.withLock { count } }
  }
  private actor RemovalSink {
    var value: (String, CloudDeleteIntent, Int64)?
    func apply(_ id: String, _ intent: CloudDeleteIntent, _ until: Int64) { value = (id, intent, until) }
  }
  private struct KeyPort: ArrivalUnlockPort {
    let key: Data
    func rootKey(storageClass: CloudStorageClass, keyEpoch: Int) async throws -> Data {
      guard storageClass == .brain, keyEpoch == 1 else { throw Chats.Failure.invalidRecord }
      return key
    }
  }
  private actor SealedParts: ArrivalReceivePartPort {
    let author: CloudPublicJWK
    var bundles: [String: ArrivalSealedBundle] = [:]
    var count: Int { bundles.count }
    init(author: CloudPublicJWK) { self.author = author }
    func add(_ bundle: ArrivalSealedBundle) { bundles[bundle.descriptor.bundleId] = bundle }
    func descriptor(bundleId: String) async throws -> ArrivalDescriptorAnswer {
      guard let bundle = bundles[bundleId] else { throw Chats.Failure.invalidRange }
      return try .init(requestId: "50000000-0000-4000-8000-000000000005",
        descriptorHash: CloudArrivalWire.descriptorHash(bundle.descriptor), descriptor: bundle.descriptor,
        authorSignPublicJwk: author)
    }
    func download(descriptor: ArrivalDescriptor, partNumber: Int) async throws -> Data {
      guard partNumber == 1, let bundle = bundles[descriptor.bundleId], bundle.descriptor == descriptor else { throw Chats.Failure.invalidRange }
      return bundle.ciphertext
    }
  }
  private final class Memory: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [String: Data] = [:]
    private var caches: [String: Data] = [:]
    private var corrupt = Set<String>()
    private var offsets: [Int64] = []
    private var fetched: [String] = []
    private var kept: [String] = []
    private var writes: [String: Data] = [:]
    private var committed = 0
    var storedOffsets: [Int64] { lock.withLock { offsets } }
    var fetches: [String] { lock.withLock { fetched } }
    var commits: Int { lock.withLock { committed } }
    var retained: [String] { lock.withLock { kept } }
    var outputs: [String: Data] { lock.withLock { writes } }
    func store(_ source: Chats.Source, version: String, raw: Chats.Raw, offset: Int64, length: Int, hash: String) throws -> ArrivalSlice {
      var data = Data()
      while data.count < length {
        let next = try raw.read(offset + Int64(data.count), min(Paths.bufferBytes, length - data.count))
        guard !next.isEmpty else { throw Chats.Failure.invalidRange }
        data.append(next)
      }
      guard data.count == length, CloudSyncBytes.hash(data) == hash else { throw Chats.Failure.invalidRange }
      let id = UUID().uuidString.lowercased()
      lock.withLock {
        parts[id] = data
        offsets.append(offset)
      }
      return .init(bundleId: id, partNumber: 1, offset: .zero, length: try .init(Int64(length)), sha256: hash)
    }
    func prime(_ record: Chats.Record, bytes: Data) { lock.withLock { caches[record.versionId] = bytes } }
    func corruptOnce(_ id: String) { lock.withLock { _ = corrupt.insert(id) } }
    func cached(_ record: Chats.Record) -> Data { lock.withLock { caches[record.versionId] ?? Data() } }
    func retain(_ id: String) { lock.withLock { kept.append(id) } }
    func receive(_ record: Chats.Record) -> Chats.ReceivePorts {
      .init(read: { offset, count in
        self.lock.withLock {
          let bytes = self.caches[record.versionId] ?? Data()
          guard offset >= 0, offset < Int64(bytes.count) else { return Data() }
          return bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
        }
      }, write: { offset, bytes in
        self.lock.withLock {
          var data = self.caches[record.versionId] ?? Data()
          let end = Int(offset) + bytes.count
          if data.count < end { data.append(Data(count: end - data.count)) }
          data.replaceSubrange(Int(offset)..<end, with: bytes)
          self.caches[record.versionId] = data
        }
      }, fetch: { range in
        let slice = range.slice
        return try self.lock.withLock {
          self.fetched.append(slice.bundleId)
          guard let bytes = self.parts[slice.bundleId] else { throw Chats.Failure.invalidRange }
          if self.corrupt.remove(slice.bundleId) != nil { return Data(repeating: 0x3f, count: bytes.count) }
          return bytes
        }
      })
    }
    func commit(_ plan: Chats.Placement) throws {
      guard plan.expectedRevision == "fixture-revision" else { throw Chats.Failure.ownerConflict }
      var output = Data()
      try plan.projection.project(entry: plan.entry, original: plan.raw.read, write: { offset, bytes in
        guard offset == Int64(output.count) else { throw Chats.Failure.invalidRange }
        output.append(bytes)
      })
      lock.withLock {
        writes[plan.destination.template] = output
        committed += 1
      }
    }
  }
}
