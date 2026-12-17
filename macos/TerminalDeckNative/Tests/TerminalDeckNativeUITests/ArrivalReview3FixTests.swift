import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// Ordinary owners, with no Arrival binding, service, account or writer reservation installed.
/// Scratch storage and a scripted WhatsApp transport only; no person's files or network.
@MainActor
final class ArrivalReview3FixTests: XCTestCase {
  func testLegacyBinRetriesAfterTemporaryWriteFailureWithoutOverwritingQuarantine() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("bin.json")
    let owner = BackendCloudChatsDeleteOwner(bin: { _, _, _ in true }, file: file, clock: { 1000 })
    // A directory at the journal's destination makes the first atomic publish fail.
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    for number in 1...2 {
      if number == 2 { try FileManager.default.removeItem(at: file) }
      _ = try await owner.deleteItems([.init(id: "chat-\(number)", kind: "chat", name: "Chat")],
        scope: .everywhere, by: .init(by: .person, mac: "fixture", macName: "Fixture", at: 1000, group: "group-\(number)"))
    }
    let reopened = BackendCloudChatsDeleteOwner(bin: { _, _, _ in true }, file: file, clock: { 1000 })
    let groups = try await reopened.binGroups()
    XCTAssertEqual(Set(groups.map(\.id)), ["group-1", "group-2"])
    let quarantine = Data("{\"format\":999}".utf8)
    try quarantine.write(to: file)
    let unreadable = BackendCloudChatsDeleteOwner(bin: { _, _, _ in true }, file: file)
    _ = try await unreadable.deleteItems([.init(id: "chat-3", kind: "chat", name: "Chat")],
      scope: .everywhere, by: .init(by: .person, mac: "fixture", macName: "Fixture", at: 1000, group: "group-3"))
    XCTAssertEqual(try Data(contentsOf: file), quarantine)
  }

  func testProfileDeleteCleansTabsAndBookmarksAndReleasesFailedRetirementWithArrivalOff() async throws {
    let root = try scratch(), native = try Review3Browser(root: root)
    defer { try? FileManager.default.removeItem(at: root) }
    let profiles = try BackendBrowserProfiles(dataRoot: root, requireWriter: {},
      deleteWebsiteData: { id in try await native.clear(id) },
      completeDeletion: { id, deleted in try await native.complete(id, deleted: deleted) })
    try await profiles.open()
    let profile = try await profiles.create(name: "Retire me")
    let tab = native.tabs.create(profile: profile.id, show: false)
    XCTAssertEqual(native.bookmarks.toggle(profile: profile.id, url: URL(string: "https://old.example.test"), title: "Old", favicon: nil), true)
    try native.bookmarks.flush()
    native.fail = true
    do { _ = try await profiles.delete(id: profile.id); XCTFail("Expected website-data failure") } catch { }
    try native.gate.requireOrdinaryAccess(profile.id)
    try await profiles.requireProfile(profile.id)
    XCTAssertNotNil(native.tabs.tab(tab.id))
    native.fail = false
    _ = try await profiles.delete(id: profile.id)
    XCTAssertNil(native.tabs.tab(tab.id))
    XCTAssertTrue(native.bookmarks.list(profile: profile.id).isEmpty)
    XCTAssertEqual(native.bookmarks.toggle(profile: "default", url: URL(string: "https://new.example.test"), title: "New", favicon: nil), true)
    try native.bookmarks.flush()
    let reopened = NativeBrowserBookmarksStore(file: root.appendingPathComponent("bookmarks.json"))
    XCTAssertEqual(reopened.all.map(\.title), ["New"])
  }

  func testSavedReceiverChangeReplacesFailedReaderFromSavedPositionWithArrivalOff() async throws {
    let id = "wa-fixture", key = "synthetic-review3-key"
    var record = WhatsAppAgentRecord(id: id, name: "Fixture", receiver: .hoot, readerID: "fixture", offset: 5, addedAt: 0)
    record.keyID = WhatsAppAgentIDs.fingerprint(key)
    let settings = Review3Settings(record), transport = WhatsAppFakeTransport()
    await transport.scriptPolls([.messages([], next: 6)])
    let clock = BackendWhatsAppLink.Clock(now: { Date() }, sleep: { _ in try? await Task.sleep(for: .milliseconds(5)) })
    let engine = BackendWhatsAppAgents(transport: transport, settings: settings, keys: WhatsAppKeysInMemory([id: key]),
      presence: Review3Presence(), receivers: Review3Receivers(), clock: clock)
    await engine.start()
    addTeardownBlock { await engine.stop(); try? await engine.arrivalDrainStoppedReaders() }
    let firstValue = await engine.link(id)
    let first = try XCTUnwrap(firstValue)
    try await until { !(await first.isRunning) }
    let failedRecord = await settings.records().first
    XCTAssertEqual(failedRecord?.offset, 5)
    do { try await engine.setReceiver(id, .session(id: "session", name: "Session")); XCTFail("Expected settings failure") } catch { }
    let stillFirst = await engine.link(id)
    XCTAssertTrue(stillFirst === first)
    await settings.recover()
    try await engine.setReceiver(id, .session(id: "session", name: "Session"))
    try await until {
      guard let link = await engine.link(id) else { return false }
      return link !== first
    }
    let replacementValue = await engine.link(id)
    let replacement = try XCTUnwrap(replacementValue)
    XCTAssertFalse(replacement === first)
    try await until { await transport.polls.count >= 2 }
    let polls = await transport.polls
    XCTAssertEqual(polls[1].offset, 5)
    let saved = await settings.records().first
    XCTAssertEqual(saved?.offset, 5)
    XCTAssertEqual(saved?.receiver, .session(id: "session", name: "Session"))
    let running = await replacement.isRunning
    XCTAssertTrue(running)
  }

  private func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("arrival-review3-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  private func until(_ condition: () async -> Bool) async throws {
    for _ in 0..<400 {
      if await condition() { return }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("Reader did not reach the expected state")
    throw CloudFailure.unavailable
  }
}

@MainActor
private final class Review3Browser {
  let gate = NativeArrivalBrowserProfileGate()
  let tabs = NativeBrowserTabs(persist: false)
  let bookmarks: NativeBrowserBookmarksStore
  var fail = false
  init(root: URL) throws {
    bookmarks = NativeBrowserBookmarksStore(file: root.appendingPathComponent("bookmarks.json"))
    try tabs.arrivalB7UseProfileGate(gate)
    try bookmarks.arrivalB7UseProfileGate(gate)
  }
  func clear(_ id: String) async throws {
    try await gate.retire(profileID: id)
    XCTAssertThrowsError(try gate.requireOrdinaryAccess(id))
    if fail { throw CloudFailure.unavailable }
    try gate.withRetirementCleanup(profileID: id) {
      for tab in tabs.tabs where tab.profile == id { tabs.close(tab.id) }
    }
  }
  func complete(_ id: String, deleted: Bool) throws {
    defer { gate.endRetirement(profileID: id) }
    if deleted {
      try gate.withRetirementCleanup(profileID: id) {
        try bookmarks.dropProfile(id)
        try bookmarks.flush()
      }
    }
  }
}

private actor Review3Settings: WhatsAppSettingsPort {
  private var saved: WhatsAppAgentRecord
  private var failing = true
  init(_ record: WhatsAppAgentRecord) { saved = record }
  func records() -> [WhatsAppAgentRecord] { [saved] }
  func observe(_ changed: @escaping @Sendable () -> Void) { }
  func save(_ record: WhatsAppAgentRecord) throws {
    if failing { throw CloudFailure.unavailable }
    saved = record
  }
  func recover() { failing = false }
}
private struct Review3Presence: WhatsAppPresencePort {
  func thisComputer() -> WhatsAppComputer { .init(id: "fixture", name: "Fixture") }
  func lastSeen(_ computerID: String) -> Date? { nil }
  func name(_ computerID: String) -> String? { "Fixture" }
}
private struct Review3Receivers: WhatsAppReceiverPort {
  func target(for receiver: WhatsAppReceiver, conversationName: String, agentID: String) -> WhatsAppTarget? { nil }
  func say(_ target: WhatsAppTarget, text: String, attachments: [WhatsAppAttachment]) { }
  func turn(_ target: WhatsAppTarget) -> WhatsAppTurn? { nil }
  func approve(_ target: WhatsAppTarget, approvalID: String, allow: Bool) -> Bool { false }
  func type(_ target: WhatsAppTarget, text: String) { }
  func screen(_ target: WhatsAppTarget) -> String? { nil }
  func isOpen(_ target: WhatsAppTarget) -> Bool { true }
  func isToolSession(_ target: WhatsAppTarget, _ sessionID: String) -> Bool { false }
}
