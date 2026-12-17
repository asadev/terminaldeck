import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

final class ArrivalB6SessionMoveTests: XCTestCase, @unchecked Sendable {
  func testLedgerCutIncludesPendingHeldFailedAndLiveInItsExistingOrder() async throws {
    let old = B6MoveFixture.saved("old", title: "Older conversation")
    let failed = B6MoveFixture.saved("failed", title: "Failed conversation")
    let state = NativeStateStore(initialState: NativeStateStore.defaults.setting("openSessions", .array([old, failed])))
    let ledger = try await BackendNativeLedger.activate(store: state)
    _ = try await state.holdSession(failed, reason: "Synthetic provider refusal")
    try await state.ledgerNote("live-process", saved: B6MoveFixture.saved("live", title: "Live conversation"))
    let rows = try await ledger.arrivalSessionSnapshot()
    XCTAssertEqual(rows.compactMap { $0["tabKey"].string }, ["old", "failed", "live"])
    let held = try await ledger.held()
    XCTAssertEqual(held.count, 1)
  }

  func testSessionProjectionKeepsAgentFailedAndOlderRowsWithoutAnAgeFilter() throws {
    let saved = [B6MoveFixture.saved("old", title: "Old"), B6MoveFixture.saved("failed", title: "Failed")]
    let agent = try B6MoveFixture.meta(id: "agent-process", tab: nil, title: "Agent started", chat: true, exitCode: 1, origin: "app")
    let old = try B6MoveFixture.meta(id: "old-process", tab: "old", title: "Old", chat: false, exitCode: 0, createdAt: 1)
    let rows = try BackendArrivalB6SessionRows.project(saved: saved, live: [agent], archived: [old], cloud: [], names: [:])
    XCTAssertEqual(rows.rows.map(\.id), ["old", "failed", "agent-process"])
    XCTAssertEqual(rows.rows.map(\.name), ["Old", "Failed", "Agent started"])
    XCTAssertEqual(rows.rows.map(\.type), [.terminal, .terminal, .chat])
    XCTAssertEqual(rows.aliases["old-process"], "old")
  }

  func testRestoredProcessAndOlderJobShareTheirRealCloudAlias() throws {
    let active = try B6MoveFixture.meta(id: "new-process", tab: "stable", title: "Current name", chat: true)
    let previous = try B6MoveFixture.meta(id: "old-process", tab: "stable", title: "Old name", chat: true, exitCode: 0)
    let cloud = BackendArrivalAppChats.SessionRow(id: "stable", name: "Cloud name", type: .chat)
    let cut = try BackendArrivalB6SessionRows.project(saved: [B6MoveFixture.saved("stable", title: "Saved name")],
      live: [active], archived: [previous], cloud: [cloud], names: ["new-process": "Renamed here"])
    XCTAssertEqual(cut.rows.count, 1)
    XCTAssertEqual(cut.rows.first?.name, "Renamed here")
    XCTAssertEqual(cut.aliases, ["new-process": "stable", "old-process": "stable"])
  }

  func testTwoLiveProcessesCannotClaimOneStableRow() throws {
    let one = try B6MoveFixture.meta(id: "one", tab: "stable", title: "One", chat: true)
    let two = try B6MoveFixture.meta(id: "two", tab: "stable", title: "Two", chat: true)
    XCTAssertThrowsError(try BackendArrivalB6SessionRows.project(saved: [], live: [one, two], archived: [], cloud: [], names: [:]))
  }

  func testUnknownNameIsUnavailableInsteadOfInvented() throws {
    let row = B6MoveFixture.saved("unknown", title: nil)
    XCTAssertThrowsError(try BackendArrivalB6SessionRows.project(saved: [row], live: [], archived: [], cloud: [], names: [:]))
  }

  func testCloudRowsRetainTheirGivenOrderAndDoNotInventPeerPresence() throws {
    let rows: [BackendArrivalAppChats.SessionRow] = [
      .init(id: "older", name: "Older", type: .chat), .init(id: "agent", name: "Agent", type: .terminal)
    ]
    let cut = try BackendArrivalB6SessionRows.project(saved: [], live: [], archived: [], cloud: rows, names: [:])
    XCTAssertEqual(cut.rows, rows)
    let projected = try NativeArrivalW4AIRows.cloud([], authoritative: cut.rows, othersOnly: true)
    XCTAssertTrue(projected.isEmpty)
    let encoded = String(decoding: try JSONEncoder().encode(cut.rows), as: UTF8.self)
    XCTAssertFalse(encoded.contains("machine"))
    XCTAssertFalse(encoded.contains("presence"))
  }

  func testArchivedJobInventoryDoesNotOpenItInTheManager() async throws {
    let scratch = try B6MoveScratch()
    defer { scratch.remove() }
    let meta = try B6MoveFixture.meta(id: "finished-agent", tab: "stable-agent", title: "Failed agent", chat: true, exitCode: 1)
    let job = BackendTeamChatRecord(session: meta,
      job: .init(fromID: "agent", fromName: "Agent", agentID: "worker", agentName: "Worker", title: "Saved work"),
      finishedAt: Date(timeIntervalSince1970: 1), result: "Synthetic failure", failed: true, key: "stable-agent")
    let folder = scratch.root.appendingPathComponent("chats/stable-agent")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let original = try JSONEncoder().encode(job)
    try original.write(to: folder.appendingPathComponent("job.json"))
    let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
    let chats = BackendSessionChats(manager: manager, directory: scratch.root.appendingPathComponent("chats"), publish: { _, _ in })
    let archived = try await chats.arrivalArchivedSessions()
    XCTAssertEqual(archived, [meta])
    XCTAssertTrue(manager.list().isEmpty)
    XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("job.json")), original)
  }

  func testUnreadableArchivedJobIsNotACompleteEmptyInventory() async throws {
    let scratch = try B6MoveScratch()
    defer { scratch.remove() }
    let folder = scratch.root.appendingPathComponent("chats/broken")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("broken json".utf8).write(to: folder.appendingPathComponent("job.json"))
    let manager = BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in })
    let chats = BackendSessionChats(manager: manager, directory: scratch.root.appendingPathComponent("chats"), publish: { _, _ in })
    do { _ = try await chats.arrivalArchivedSessions(); XCTFail("A broken retained row cannot disappear") } catch {}
    XCTAssertTrue(manager.list().isEmpty)
  }

  func testSettingsCompareAndSavePreservesOffsetSendingCreatorAndKey() async throws {
    let scratch = try B6MoveScratch()
    defer { scratch.remove() }
    let store = BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: scratch.root, writable: true))
    let before = B6MoveFixture.agent()
    try await store.save(before)
    var after = before
    after.receiver = .session(id: "local-arrival", name: "Same chat")
    after.readerID = "this-device"
    try await store.arrivalCompareAndSave(after, expecting: before, authority: B6MoveFixture.authority())
    let read = try await store.arrivalReadBack(before.id)
    XCTAssertEqual(read, after)
    XCTAssertEqual(read.offset, before.offset)
    XCTAssertEqual(read.sending, before.sending)
    XCTAssertEqual(read.creator, before.creator)
    XCTAssertEqual(read.keyID, before.keyID)
  }

  func testSettingsCASCannotReplaceANewerReceiverChoice() async throws {
    let scratch = try B6MoveScratch()
    defer { scratch.remove() }
    let store = BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: scratch.root, writable: true))
    let before = B6MoveFixture.agent()
    try await store.save(before)
    var chosen = before
    chosen.receiver = .nowhere
    try await store.save(chosen)
    do {
      try await store.arrivalCompareAndSave(before, expecting: before, authority: B6MoveFixture.authority())
      XCTFail("An old move cannot undo his newer choice")
    } catch let error as BackendArrivalAppChats.Failure { XCTAssertEqual(error, .ownerConflict) }
    let current = try await store.arrivalReadBack(before.id)
    XCTAssertEqual(current, chosen)
  }

  func testDetachedW4CannotCommitSettings() async throws {
    let scratch = try B6MoveScratch()
    defer { scratch.remove() }
    let store = BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: scratch.root, writable: true))
    let before = B6MoveFixture.agent()
    try await store.save(before)
    let authority = B6MoveFixture.authority()
    authority.stop()
    var changed = before
    changed.sending = true
    do { try await store.arrivalCompareAndSave(changed, expecting: before, authority: authority); XCTFail("Detached") }
    catch is CancellationError {}
    let current = try await store.arrivalReadBack(before.id)
    XCTAssertEqual(current, before)
  }

  func testW3AccountAndAttachmentEachFenceTheSameSettingsWriter() async throws {
    // Two expanded cases: retired account and retired W3 attachment.
    for retireAccount in [true, false] {
      let scratch = try B6MoveScratch()
      defer { scratch.remove() }
      let store = BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: scratch.root, writable: true))
      let before = B6MoveFixture.agent()
      try await store.save(before)
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      if retireAccount { account.invalidate() } else { attachment.invalidate() }
      var changed = before
      changed.sending = true
      do {
        try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
          try await store.save(changed)
        }
        XCTFail("Both W3 fences are required at the settings write")
      } catch is CancellationError {}
      let current = try await store.arrivalReadBack(before.id)
      XCTAssertEqual(current, before)
    }
  }

  func testChatTimestampCannotChooseBetweenDifferentSettingRecords() async throws {
    let scratch = try B6MoveScratch()
    defer { scratch.remove() }
    let store = BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: scratch.root, writable: true))
    let current = B6MoveFixture.agent()
    try await store.save(current)
    var old = current
    old.sending = true
    do {
      _ = try await store.arrivalWinningRecord(old, modifiedAt: 1_795_000_000_000)
      XCTFail("A chat timestamp is not the setting revision")
    } catch let error as BackendArrivalB6Unavailable { XCTAssertEqual(error, .originalRevision) }
    let winner = try await store.arrivalReadBack(current.id)
    XCTAssertEqual(winner, current)
  }

  func testIdenticalSettingReplayReadsBackWithoutChangingItsFields() async throws {
    let scratch = try B6MoveScratch()
    defer { scratch.remove() }
    let settings = BackendAppSettingsStore(userData: scratch.root, writable: true)
    let store = BackendWhatsAppSettingsStore(store: settings)
    let record = B6MoveFixture.agent()
    try await store.save(record)
    let file = scratch.root.appendingPathComponent("settings.json"), bytes = try Data(contentsOf: file)
    let first = try await store.arrivalWinningRecord(record, modifiedAt: 1)
    let second = try await store.arrivalWinningRecord(record, modifiedAt: 1)
    XCTAssertEqual(first, second)
    XCTAssertEqual(try Data(contentsOf: file), bytes)
  }

  func testUnavailableMoveCannotCreateAnotherReaderOrInvokeTheAliasHandoff() async throws {
    let scratch = try B6MoveScratch()
    defer { scratch.remove() }
    let settings = BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: scratch.root, writable: true))
    let record = B6MoveFixture.agent()
    try await settings.save(record)
    let transport = B6MoveTransport(), receiver = B6MoveReceiver(), calls = B6MoveCalls()
    let keys = WhatsAppKeysInMemory([record.id: "synthetic-key-only"])
    let engine = BackendWhatsAppAgents(transport: transport, settings: settings, keys: keys,
      presence: B6MovePresence(), receivers: receiver)
    do {
      try await engine.withArrivalSessionMove(B6MoveFixture.appRecord(record)) { _ in await calls.called() }
      XCTFail("Cancellation without a real drain receipt is unavailable")
    } catch let error as BackendArrivalB6Unavailable { XCTAssertEqual(error, .readerDrain) }
    let count = await calls.count, polls = await transport.polls, readers = await engine.readHere()
    XCTAssertEqual(count, 0)
    XCTAssertEqual(polls, 0)
    XCTAssertTrue(readers.isEmpty)
    let after = try await settings.arrivalReadBack(record.id)
    XCTAssertEqual(after, record)
    let key = try await keys.key(record.id)
    XCTAssertEqual(key, "synthetic-key-only")
  }

  func testMoveRefusalDuringAnInFlightPollKeepsExactlyOneReaderAndItsPosition() async throws {
    let scratch = try B6MoveScratch()
    defer { scratch.remove() }
    let settings = BackendWhatsAppSettingsStore(store: BackendAppSettingsStore(userData: scratch.root, writable: true))
    var record = B6MoveFixture.agent()
    record.readerID = "this-device"
    let syntheticKey = "synthetic-reader-key"
    record.keyID = WhatsAppAgentIDs.fingerprint(syntheticKey)
    try await settings.save(record)
    let transport = B6MoveTransport(hold: true), calls = B6MoveCalls()
    let engine = BackendWhatsAppAgents(transport: transport, settings: settings,
      keys: WhatsAppKeysInMemory([record.id: syntheticKey]), presence: B6MovePresence(), receivers: B6MoveReceiver())
    await engine.start()
    await transport.waitForPoll()
    do {
      try await engine.withArrivalSessionMove(B6MoveFixture.appRecord(record)) { _ in await calls.called() }
      XCTFail("An in-flight reader without a drain receipt cannot be handed over")
    } catch let error as BackendArrivalB6Unavailable { XCTAssertEqual(error, .readerDrain) }
    let maximum = await transport.maximumReaders, active = await transport.activeReaders
    let offsets = await transport.offsets, count = await calls.count
    XCTAssertEqual(maximum, 1)
    XCTAssertEqual(active, 1)
    XCTAssertEqual(offsets, [record.offset])
    XCTAssertEqual(count, 0)
    let after = try await settings.arrivalReadBack(record.id)
    XCTAssertEqual(after, record)
    await engine.stop()
    await transport.releasePoll()
  }

  func testCancellingOneStateSubscriptionLeavesTheOtherAttached() async throws {
    let state = NativeStateStore(), oldCalls = B6MoveCounter(), newCalls = B6MoveCounter()
    let old = await state.observeSnapshot { _ in oldCalls.called() }
    let newer = await state.observeSnapshot { _ in newCalls.called() }
    await old.cancelAndWait()
    let beforeOld = oldCalls.count, beforeNew = newCalls.count
    _ = try await state.setPreferences(.object([.init("theme", .string("light"))]))
    XCTAssertEqual(oldCalls.count, beforeOld)
    XCTAssertEqual(newCalls.count, beforeNew + 1)
    await newer.cancelAndWait()
  }

}

private struct B6MoveScratch {
  let root: URL
  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-b6-move-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }
  func remove() { try? FileManager.default.removeItem(at: root) }
}
private enum B6MoveFixture {
  static func saved(_ key: String, title: String?) -> NativeRPCValue {
    var value = NativeRPCValue.object([.init("tabKey", .string(key)), .init("cwd", .string("/synthetic/project")),
      .init("provider", .string("claude"))])
    if let title { value = value.setting("title", .string(title)) }
    return value
  }
  static func meta(id: String, tab: String?, title: String, chat: Bool, exitCode: Int? = nil,
    createdAt: Double = 10, origin: String? = nil) throws -> BackendSessionMeta {
    var value = NativeRPCValue.object([.init("id", .string(id)), .init("cwd", .string("/synthetic/project")),
      .init("title", .string(title)), .init("provider", .string("claude")), .init("createdAt", .number(createdAt)),
      .init("resumed", .bool(false)), .init("chat", .bool(chat)), .init("exitCode", exitCode.map { .number(Double($0)) } ?? .null)])
    if let tab { value = value.setting("tabKey", .string(tab)) }
    if let origin { value = value.setting("origin", .string(origin)) }
    return try JSONDecoder().decode(BackendSessionMeta.self, from: value.encodedJSON())
  }
  static func authority() -> BackendArrivalW4AI.Authority {
    .init(subject: "synthetic-b6-account", deviceId: "60000000-0000-4000-8000-000000000006", lifetime: .init(), check: {})
  }
  static func agent() -> WhatsAppAgentRecord {
    var record = WhatsAppAgentRecord(id: "wa-synthetic", name: "My agent", receiver: .session(id: "old-local", name: "Same chat"),
      readerID: "old-device", creator: "user:synthetic", offset: 9_007_199_254_740_993, addedAt: 1, sending: false)
    record.cloudSessionID = "stable-chat"
    record.keyID = "synthetic-fingerprint"
    return record
  }
  static func appRecord(_ agent: WhatsAppAgentRecord) throws -> BackendArrivalAppChats.Record {
    let identity = try BackendArrivalAppChats.Identity(recordId: "native-chat", conversationId: "stable-chat", kind: .chat,
      file: PortablePath(anchor: .deck, segments: ["session-chats", "stable-chat", "chat.json"]),
      row: .init(id: "stable-chat", name: "Same chat", type: .chat), whatsapp: [.init(record: agent)])
    return try .init(owner: .app, sourceId: "session-chats", relative: "stable-chat/chat.json", identity: identity,
      rawBytes: ArrivalCounter(0), rawSha256: CloudSyncBytes.hash(Data()), normalizedSha256: CloudSyncBytes.hash(Data()),
      ranges: [], versionId: "60000000-0000-4000-8000-000000000016", parents: [],
      originDeviceId: "60000000-0000-4000-8000-000000000006", modifiedAt: 1, keyEpoch: 1)
  }
}
private actor B6MoveCalls {
  var count = 0
  func called() { count += 1 }
}
private struct B6MovePresence: WhatsAppPresencePort {
  func thisComputer() async -> WhatsAppComputer { .init(id: "this-device", name: "Fixture") }
  func lastSeen(_ computerID: String) async -> Date? { nil }
  func name(_ computerID: String) async -> String? { nil }
}
private actor B6MoveTransport: WhatsAppTransport {
  var polls = 0
  var activeReaders = 0
  var maximumReaders = 0
  var offsets: [Int64?] = []
  private let hold: Bool
  private var pollWaiter: CheckedContinuation<Void, Never>?
  private var startedWaiter: CheckedContinuation<Void, Never>?
  init(hold: Bool = false) { self.hold = hold }
  func waitForPoll() async {
    if activeReaders > 0 { return }
    await withCheckedContinuation { startedWaiter = $0 }
  }
  func releasePoll() { pollWaiter?.resume(); pollWaiter = nil }
  func check(key: String) async -> WhatsAppKeyCheck { .accepted }
  func poll(key: String, offset: Int64?, timeout: Int) async -> WhatsAppPoll {
    polls += 1
    offsets.append(offset)
    activeReaders += 1
    maximumReaders = max(maximumReaders, activeReaders)
    startedWaiter?.resume(); startedWaiter = nil
    if hold { await withCheckedContinuation { pollWaiter = $0 } }
    activeReaders -= 1
    return .nothing
  }
  func markRead(key: String, messageID: String, typing: Bool) async -> WhatsAppSent { .sent }
  func send(key: String, to: String, text: String) async -> WhatsAppSent { .sent }
  func media(key: String, id: String, limit: Int) async -> WhatsAppMedia? { nil }
}
private actor B6MoveReceiver: WhatsAppReceiverPort {
  func target(for receiver: WhatsAppReceiver, conversationName: String, agentID: String) async throws -> WhatsAppTarget? { nil }
  func say(_ target: WhatsAppTarget, text: String, attachments: [WhatsAppAttachment]) async throws { throw CloudFailure.unavailable }
  func turn(_ target: WhatsAppTarget) async -> WhatsAppTurn? { nil }
  func approve(_ target: WhatsAppTarget, approvalID: String, allow: Bool) async throws -> Bool { false }
  func type(_ target: WhatsAppTarget, text: String) async throws { throw CloudFailure.unavailable }
  func screen(_ target: WhatsAppTarget) async -> String? { nil }
  func isOpen(_ target: WhatsAppTarget) async -> Bool { false }
  func isToolSession(_ target: WhatsAppTarget, _ sessionID: String) async -> Bool { false }
}

private final class B6MoveCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  var count: Int { lock.withLock { value } }
  func called() { lock.withLock { value += 1 } }
}
