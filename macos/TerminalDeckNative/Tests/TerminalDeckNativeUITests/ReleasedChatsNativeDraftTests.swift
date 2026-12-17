import Foundation
import XCTest
import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@MainActor final class ReleasedChatsNativeDraftTests: XCTestCase {
  private func isolated(_ body: @MainActor (URL, UserDefaults, UserDefaults) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("released-native-drafts-" + UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let aName = "released-drafts-a-" + UUID().uuidString, bName = "released-drafts-b-" + UUID().uuidString
    let a = try XCTUnwrap(UserDefaults(suiteName: aName)), b = try XCTUnwrap(UserDefaults(suiteName: bName))
    let oldDefaults = NativeChatOutbox.defaults, oldDirectory = NativeChatOutbox.directory
    NativeChatOutbox.directory = nil
    defer {
      NativeChatOutbox.defaults = oldDefaults; NativeChatOutbox.directory = oldDirectory
      a.removePersistentDomain(forName: aName); b.removePersistentDomain(forName: bName)
      try? FileManager.default.removeItem(at: root)
    }
    try await body(root, a, b)
  }
  private func transfer(_ root: URL) async throws -> BackendCloudBrainFiles {
    let a = try BackendCloudBrainAppChats.adapter(dataRoot: root.appendingPathComponent("a"), hootRoot: root.appendingPathComponent("a/hoot"),
      deviceId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", stateRoot: root.appendingPathComponent("a-state"))
    let b = try BackendCloudBrainAppChats.adapter(dataRoot: root.appendingPathComponent("b"), hootRoot: root.appendingPathComponent("b/hoot"),
      deviceId: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", stateRoot: root.appendingPathComponent("b-state"))
    for try await page in await a.snapshotPages(cut: .init(snapshotId: UUID().uuidString.lowercased(), at: 1000, watermarks: [:])) {
      guard !page.operations.isEmpty else { continue }
      let operations = try CloudSyncPack.decode(CloudSyncPack.encode(page.operations))
      let prepared = try await b.validateIncoming(operations, files: [])
      let receipt = try await b.applyPrepared(prepared, origin: .init(deviceId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", sequence: .init(1)))
      let checked = try await b.verify(receipt)
      XCTAssertTrue(checked.verified)
    }
    return b
  }

  func testRealNativeOutboxDraftsAndMediaArriveHeldWithRawOriginalKept() async throws {
    try await isolated { root, aDefaults, bDefaults in
      NativeChatOutbox.defaults = aDefaults
      let media = root.appendingPathComponent("picture.png")
      let bytes = Data([0x89, 0x50, 0x4e, 0x47, 0, 3, 2, 1])
      try bytes.write(to: media)
      var draft = HootComposerDraft(); draft.text = "Keep this unsent draft"; draft.attachments = [.init(url: media)]
      try NativeChatOutbox.save("hoot", name: "Hoot", entries: [.init(id: "q1", draft: draft, context: nil, held: false, problem: nil)], draft: draft)
      // Migrate the actual existing defaults owner, then capture its real durable files.
      try NativeChatOutbox.use(dataRoot: root.appendingPathComponent("a"))
      let key = CloudSyncBytes.hash(Data("hoot".utf8))
      let raw = try Data(contentsOf: root.appendingPathComponent("a/chat-drafts/" + key + "/draft.json"))
      let b = try await transfer(root)
      try FileManager.default.removeItem(at: media) // B cannot read the original Mac's attachment.
      NativeChatOutbox.defaults = bDefaults
      try NativeChatOutbox.use(dataRoot: root.appendingPathComponent("b"))
      let saved = try XCTUnwrap(NativeChatOutbox.load("hoot"))
      XCTAssertEqual(saved.draft?.text, draft.text)
      XCTAssertEqual(saved.entries.count, 1)
      XCTAssertTrue(saved.entries[0].held)
      let attachment = try XCTUnwrap(saved.draft?.attachments.first?.url)
      XCTAssertTrue(attachment.path.hasPrefix(root.appendingPathComponent("b/chat-drafts").path + "/"))
      XCTAssertEqual(try Data(contentsOf: attachment), bytes)
      let kept = try await b.retainedVersions(key: "file/native-drafts/" + key + "/draft.json")
      let hash = try XCTUnwrap(kept.first?.rawHash)
      let original = try await b.readRetained(rawHash: hash, offset: 0, limit: raw.count)
      XCTAssertEqual(original, raw)
      let model = NativeHootChatModel(source: .hoot)
      XCTAssertEqual(model.composerDraft.text, draft.text)
      XCTAssertEqual(model.queuedMessageCount, 1)
    }
  }

  func testAnEmptyDraftValueDoesNotResurrectAClearedComposer() async throws {
    try await isolated { root, aDefaults, bDefaults in
      NativeChatOutbox.defaults = aDefaults
      try NativeChatOutbox.use(dataRoot: root.appendingPathComponent("a"))
      var draft = HootComposerDraft(); draft.text = "cleared before sign-in"
      try NativeChatOutbox.save("hoot", name: "Hoot", entries: [], draft: draft)
      NativeChatOutbox.remove("hoot")
      NativeChatOutbox.waitForWrites() // the durable files are written off the main thread
      _ = try await transfer(root)
      NativeChatOutbox.defaults = bDefaults
      try NativeChatOutbox.use(dataRoot: root.appendingPathComponent("b"))
      XCTAssertNil(NativeChatOutbox.load("hoot"))
      XCTAssertFalse(NativeChatOutbox.sessions.contains("hoot"))
    }
  }

  func testAnAttachmentIsCopiedOffTheMainThreadAndTheDraftReadsBackAtOnce() async throws {
    try await isolated { root, aDefaults, _ in
      NativeChatOutbox.defaults = aDefaults
      try NativeChatOutbox.use(dataRoot: root.appendingPathComponent("a"))
      let media = root.appendingPathComponent("large.bin")
      try Data(repeating: 7, count: 128 * 1024 * 1024).write(to: media)
      var draft = HootComposerDraft(); draft.text = "with a large file"; draft.attachments = [.init(url: media)]
      let started = ContinuousClock.now
      try NativeChatOutbox.save("hoot", name: "Hoot", entries: [], draft: draft)
      let took = ContinuousClock.now - started
      XCTAssertEqual(NativeChatOutbox.load("hoot")?.draft?.text, draft.text, "the composer reads its draft back at once")
      XCTAssertTrue(NativeChatOutbox.sessions.contains("hoot"))
      NativeChatOutbox.waitForWrites()
      let key = CloudSyncBytes.hash(Data("hoot".utf8))
      let saved = try XCTUnwrap(NativeChatOutbox.load("hoot"))
      let copy = try XCTUnwrap(saved.draft?.attachments.first?.url)
      XCTAssertTrue(copy.path.hasPrefix(root.appendingPathComponent("a/chat-drafts/" + key + "/media").path + "/"))
      XCTAssertEqual(try FileHandle(forReadingFrom: copy).seekToEnd(), 128 * 1024 * 1024)
      XCTAssertLessThan(took, .milliseconds(100), "hashing and copying 128 MB no longer happens inside save on the main thread")
    }
  }

  func testAnExistingLocalDraftIsKeptWhenAnotherMacArrives() async throws {
    try await isolated { root, aDefaults, bDefaults in
      var draft = HootComposerDraft(); draft.text = "A's draft"
      NativeChatOutbox.defaults = aDefaults
      try NativeChatOutbox.use(dataRoot: root.appendingPathComponent("a"))
      try NativeChatOutbox.save("hoot", name: "Hoot", entries: [], draft: draft)
      NativeChatOutbox.defaults = bDefaults
      try NativeChatOutbox.use(dataRoot: root.appendingPathComponent("b"))
      draft.text = "B's own draft"
      try NativeChatOutbox.save("hoot", name: "Hoot", entries: [], draft: draft)
      NativeChatOutbox.waitForWrites()
      _ = try await transfer(root)
      XCTAssertEqual(NativeChatOutbox.load("hoot")?.draft?.text, "B's own draft")
    }
  }
}
