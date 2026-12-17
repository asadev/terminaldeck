import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

@Suite("Released chats — inert native history and account fences", .serialized)
struct ReleasedChatsGuardTests {
  @Test func listedProviderHistoryUsesTheReleasedUploaderAndDownloaderWithoutMovingASession() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let raw = Data((#"{"type":"user","sessionId":"kept","cwd":"/Users/A/project","message":"old raw"}"# + "\n").utf8)
    try f.write("a/source.jsonl", data: raw)
    let cloud = CloudChatsTests.FakeService()
    let source = BackendCloudChats.Source(raw: f.url("a/source.jsonl"), readable: .claude, provider: .claude)
    let uploader = BackendCloudChatsUploader(send: cloud.send, directory: f.url("a/upload"))
    let item = BackendCloudChats.Listed(row: .init(sessionId: "old", name: "Kept", lastUsedAt: 1,
      cwd: "/Users/A/project", ai: "claude", kind: "terminal", status: "ended", startedAt: 0, conversationId: "kept"), source: source)
    _ = await uploader.round([item])
    for _ in 0..<10 { _ = await uploader.catchUpStep([item]) }
    #expect(cloud.held("old", "raw")?.bytes == raw)
    let readCalls = CloudLeanFixture.Box<[String]>([])
    let send: BackendCloudChatsUploader.Send = { method, path, _ in
      readCalls.value.append(method + " " + path)
      let query = URLComponents(string: "https://cloud.test" + path)?.queryItems ?? []
      let session = query.first { $0.name == "session" }?.value ?? ""
      let stream = query.first { $0.name == "stream" }?.value ?? ""
      let from = Int(query.first { $0.name == "from" }?.value ?? "") ?? 0
      guard method == "GET", path.hasPrefix("/chats/raw?"), let held = cloud.held(session, stream) else { return (404, Data()) }
      if from >= held.bytes.count {
        return (200, try NativeRPCValue.object([.init("gen", .number(Double(held.gen))), .init("length", .number(Double(held.bytes.count))), .init("done", .bool(true))]).encodedJSON())
      }
      let bytes = Data(held.bytes[from...])
      return (200, try NativeRPCValue.object([.init("gen", .number(Double(held.gen))), .init("from", .number(Double(from))),
        .init("rawLen", .number(Double(bytes.count))), .init("sha256", .string(BackendCloudChats.hex(bytes))),
        .init("gz", .string(try #require(BackendCloudChats.gzip(bytes)).base64EncodedString()))]).encodedJSON())
    }
    let gate = BackendReleasedChatGate(); gate.open()
    let history = try BackendCloudReleasedChatHistory(directory: f.url("b/history"), gate: gate)
    var row = BackendCloudSessionsRead.Row(ref: "old", name: "Kept", lastUsedAt: 1, project: nil, ai: "claude", kind: "terminal", machineName: "A", machineOn: false)
    row.cwd = "/Users/A/project"; row.conversationId = "kept"; row.startedAt = 0
    await history.listed([row], send: send)
    let files = try FileManager.default.subpathsOfDirectory(atPath: f.url("b/history").path)
      .filter { $0.hasSuffix("kept.jsonl") }
    #expect(files.count == 1)
    #expect(try Data(contentsOf: f.url("b/history/" + (try #require(files.first)))) == raw)
    #expect(readCalls.value.allSatisfy { $0.hasPrefix("GET /chats/raw?") })
    let calls = readCalls.value.count
    gate.close()
    await history.listed([row], send: send)
    #expect(readCalls.value.count == calls)
  }

  @Test func listingDoesNotLoseTheEleventhPageOfOldConversations() async throws {
    let pages = CloudLeanFixture.Box(0)
    let result = await BackendCloudSessionsRead.list({ _, path, _ in
      pages.value += 1
      let index = pages.value
      let row = BackendCloudSessionsRead.Row(ref: "ref-\(index)", name: "Old \(index)", lastUsedAt: 1,
        project: nil, ai: "claude", kind: "terminal", machineName: "A", machineOn: false)
      var value = NativeRPCValue.object([.init("sessions", .array([try NativeRPCValue.parseJSON(JSONEncoder().encode(row))]))])
      if index < 12 { value = value.setting("next", .string("page-\(index)")) }
      #expect(path.hasPrefix("/sessions?limit=500"))
      return (200, try value.encodedJSON())
    }, earlier: true)
    #expect(result?.rows.count == 12 && pages.value == 12)
  }

  @Test func signOutBetweenPreparationAndFinalFileWritePlacesNothing() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    try f.write("a/notes/n.md", "incoming")
    let a = try f.notes("a", device: f.deviceA)
    let lifetime = CloudArrivalWriteLifetime()
    let b = try f.notes("b", device: f.deviceB, projection: .custom { incoming in
      lifetime.invalidate()
      return .write(f.url("b/notes/n.md"), incoming.bytes)
    })
    let operations = try await CloudBrainFilesFixture.snapshot(a).operations
    let prepared = try await b.validateIncoming(operations, files: [])
    await #expect(throws: CancellationError.self) {
      _ = try await CloudArrivalWriteLifetime.$current.withValue(lifetime) {
        try await b.applyPrepared(prepared, origin: .init(deviceId: f.deviceA, sequence: .init(1)))
      }
    }
    #expect(!f.exists("b/notes/n.md"))
  }

  @Test func anAlreadyConstructedEmptyHootOwnerAdoptsArrivingHistoryWithoutStartingWork() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let file = f.url("b/hoot/chat.json")
    let owner = try BackendHootChatStore(file: file, provider: .claude)
    let event = HootChatEvent(conversationID: "old", turnID: "unfinished", sequence: 1, provider: .claude,
      record: .text(.user, "an unfinished message from A"), at: 1)
    try f.write("b/hoot/chat.json", data: NativeRPCValue.object([.init("provider", .string("claude")),
      .init("conversationId", .string("old")), .init("events", .array([event.wireValue]))]).encodedJSON())
    #expect(try await owner.reloadCloudHistoryIfEmpty())
    #expect(await owner.time(ofSequence: 1) == 1)
    #expect(await owner.processPID == nil)
    #expect(!(try await owner.reloadCloudHistoryIfEmpty()))
  }

  @Test func aColdImportedHootNeverReplaysTheSourceMacsUnfinishedTurn() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let at = Date().timeIntervalSince1970 * 1000 - 1000
    let event = HootChatEvent(conversationID: "unfinished", turnID: "last-turn", sequence: 1, provider: .claude,
      record: .text(.user, "this was already accepted on A"), at: at)
    let original = try NativeRPCValue.object([.init("provider", .string("claude")),
      .init("conversationId", .string("unfinished")), .init("sessionId", .string("source-cli")),
      .init("contextKey", .string("same-user-same-path")), .init("events", .array([event.wireValue]))]).encodedJSON()
    try f.write("a/hoot/chat.json", data: original)
    let source = try BackendHootChatStore(file: f.url("a/hoot/chat.json"), provider: .claude)
    #expect(await source.snapshot()["resuming"].bool == true, "the fixture really has a restartable unfinished turn")
    try f.write("b/hoot/chat.json", data: BackendCloudBrainAppChats.neutralise("chat.json", original))
    let restored = try BackendHootChatStore(file: f.url("b/hoot/chat.json"), provider: .claude)
    #expect(await restored.snapshot()["resuming"].bool == false)
    #expect(await restored.cliSessionID == nil)
    #expect(await restored.handoverPending)
    #expect(await restored.time(ofSequence: 1) == at)
    #expect(try f.read("a/hoot/chat.json") == original)
    #expect(await restored.processPID == nil)
  }

  /// P2-M5: the "came from another Mac" mark survives every save here, so an unfinished answer that arrived is
  /// readable and his to continue, and is never carried on by itself at a later start.
  @Test func anArrivedUnfinishedAnswerStaysHeldThroughSavesAndRestarts() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let at = Date().timeIntervalSince1970 * 1000 - 1000
    let event = HootChatEvent(conversationID: "unfinished", turnID: "last-turn", sequence: 1, provider: .claude,
      record: .text(.user, "this was already accepted on A"), at: at)
    let original = try NativeRPCValue.object([.init("provider", .string("claude")),
      .init("conversationId", .string("unfinished")), .init("sessionId", .string("source-cli")),
      .init("events", .array([event.wireValue]))]).encodedJSON()
    try f.write("b/hoot/chat.json", data: BackendCloudBrainAppChats.neutralise("chat.json", original))
    let arrived = try BackendHootChatStore(file: f.url("b/hoot/chat.json"), provider: .claude)
    #expect(await arrived.snapshot()["resuming"].bool == false)
    // Two saves here without a message of his (app lines in the same turn), then two restarts.
    await arrived.recordFileRestore("Restored one file.")
    await arrived.recordFileRestore("Restored another file.")
    #expect(try NativeRPCValue.parseJSON(f.read("b/hoot/chat.json"))["cloudHistoryInert"].isNullish,
      "the arrived copy's own flag is gone after a save, so only the kept mark can hold the turn")
    try await Task.sleep(for: .milliseconds(5)) // the last save is strictly before the restart
    let restarted = try BackendHootChatStore(file: f.url("b/hoot/chat.json"), provider: .claude)
    #expect(await restarted.snapshot()["resuming"].bool == false)
    #expect(await restarted.takeContinuation() == nil)
    await restarted.recordFileRestore("A third save after the restart.")
    try await Task.sleep(for: .milliseconds(5))
    let again = try BackendHootChatStore(file: f.url("b/hoot/chat.json"), provider: .claude)
    #expect(await again.snapshot()["resuming"].bool == false)
    #expect(await again.takeContinuation() == nil)
    #expect(await again.time(ofSequence: 1) == at, "the arrived conversation stays readable")
    #expect(await again.processPID == nil)
  }

  @Test func anOwnCurrentChatEchoDoesNotCreateAProjectedConflict() async throws {
    let f = try CloudBrainFilesFixture(); defer { f.close() }
    let raw = Data(#"{"provider":"claude","conversationId":"kept","events":[],"sessionId":"live-cli"}"#.utf8)
    try f.write("a/data/hoot/chat.json", data: raw)
    let a = try BackendCloudBrainAppChats.adapter(dataRoot: f.url("a/data"), hootRoot: f.url("a/data/hoot"),
      deviceId: f.deviceA, stateRoot: f.url("a/state"))
    let ops = try await CloudBrainFilesFixture.snapshot(a).operations
    let receipt = try await CloudBrainFilesFixture.apply(a, ops, device: f.deviceA)
    #expect(receipt.results.allSatisfy { $0.status == .alreadyPresent })
    #expect(try f.read("a/data/hoot/chat.json") == raw)
    #expect(try FileManager.default.subpathsOfDirectory(atPath: f.url("a/state/conflicts").path).isEmpty)
  }

}
