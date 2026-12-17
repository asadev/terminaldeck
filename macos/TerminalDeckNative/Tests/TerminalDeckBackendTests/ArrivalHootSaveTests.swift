import Foundation
import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

final class ArrivalHootSaveTests: XCTestCase, @unchecked Sendable {
    func testTwentyMegabyteRawChatSave() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-hoot-save-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("chat.json")
        // Many ordinary text records, rather than an inline image that the store would externalize.
        let paragraph = String(repeating: "A synthetic conversation keeps the original response and tool details. ", count: 300)
        let events = (1...1_024).map { n in
            HootChatEvent(conversationID: "synthetic", turnID: "turn-\(n / 2)", sequence: n,
                provider: .claude, record: .text(n.isMultiple(of: 2) ? .message : .user, id: "message-\(n)", paragraph), at: 1_000)
        }
        let fixture = try NativeRPCValue.object([.init("version", .number(1)), .init("provider", .string("claude")),
            .init("conversationId", .string("synthetic")), .init("events", .array(events.map(\.wireValue)))]).encodedJSON()
        XCTAssertGreaterThanOrEqual(fixture.count, 20 * 1_048_576)
        try fixture.write(to: file)
        let store = try BackendHootChatStore(file: file, retainAllHistory: true)
        let start = ContinuousClock.now
        // This real save changes a small header field while keeping every existing raw event.
        try await store.seedSessionConversation("synthetic-session")
        let duration = ContinuousClock.now - start
        let elapsed = Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
        print("ARRIVAL_HOOT_SAVE bytes=\(fixture.count) milliseconds=\(elapsed)")
        let saved = try BackendHootChatStore.readHistory(file: file, provider: .claude, retainAllHistory: true)
        XCTAssertEqual(saved.sessionID, "synthetic-session")
        XCTAssertEqual(saved.events, events, "Saving must preserve all raw conversations, including old records (D21).")
        let writes = await store.historyWrites
        XCTAssertEqual(writes, 1)
        let reopened = try BackendHootChatStore(file: file, retainAllHistory: true)
        let incrementalStart = ContinuousClock.now
        try await reopened.adoptClaudeMessageIDs(["message-1024": "synthetic-provider-message"])
        let incrementalDuration = ContinuousClock.now - incrementalStart
        let incrementalMilliseconds = Double(incrementalDuration.components.seconds) * 1_000
            + Double(incrementalDuration.components.attoseconds) / 1e15
        let written = await reopened.lastHistoryBytesWritten
        print("ARRIVAL_HOOT_INCREMENTAL_SAVE bytes=\(fixture.count) written=\(written) milliseconds=\(incrementalMilliseconds)")
        XCTAssertLessThan(written, 32_768, "Only the changed last record and header are written after reopening.")
        let changed = try BackendHootChatStore.readHistory(file: file, provider: .claude, retainAllHistory: true)
        XCTAssertEqual(Array(changed.events.dropLast()), Array(events.dropLast()))
        XCTAssertEqual(changed.events.last?.record.value["text"].string, events.last?.record.value["text"].string)
        XCTAssertEqual(changed.events.last?.record.value["providerMessageId"].string, "synthetic-provider-message")
    }

    func testAtomicSuffixSavesPreserveAppendMetadataRewindAndReopen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-hoot-incremental-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("chat.json")
        let store = try BackendHootChatStore(file: file, retainAllHistory: true)
        let original = (1...20).map { n in
            HootChatEvent(conversationID: "seed", turnID: "turn-\(n)", sequence: n, provider: .claude,
                record: .text(n.isMultiple(of: 2) ? .message : .user, id: "m-\(n)", String(repeating: "raw ", count: 2_000)), at: 1_000)
        }
        try await store.seedForkHistory(original)
        let before = try Data(contentsOf: file)
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        let row = NativeRPCValue.object([.init("conversationId", .string(store.conversationID)),
            .init("id", .string(UUID().uuidString)), .init("revision", .string(UUID().uuidString)), .init("status", .string("dismissed"))])
        try await store.recordRouting(row)
        let appended = try BackendHootChatStore.readHistory(file: file, provider: .claude)
        XCTAssertEqual(appended.events.count, original.count + 1)
        XCTAssertEqual(appended.events.dropLast().map(\.record), original.map(\.record))
        let appendBytes = await store.lastHistoryBytesWritten
        XCTAssertLessThan(appendBytes, before.count / 4, "APFS keeps the unchanged raw prefix shared.")
        XCTAssertEqual(try reader.readToEnd(), before, "An existing cloud reader still sees a complete old document.")
        try await store.seedSessionConversation("metadata-only")
        let metadataBytes = await store.lastHistoryBytesWritten
        XCTAssertLessThan(metadataBytes, 2_048)
        let reopened = try BackendHootChatStore(file: file, retainAllHistory: true)
        let reopenedMaterial = try await reopened.arrivalRawMaterial()
        XCTAssertEqual(reopenedMaterial.conversationID, store.conversationID)
        _ = try await store.rewind(to: 19)
        let cut = try BackendHootChatStore.readHistory(file: file, provider: .claude)
        XCTAssertEqual(cut.events.count, 18)
        try await store.undoRewind()
        let restored = try BackendHootChatStore.readHistory(file: file, provider: .claude)
        XCTAssertEqual(restored.events, appended.events)
        let raw = try NativeRPCValue.parseJSON(Data(contentsOf: file))
        XCTAssertEqual(raw["version"].number, 1)
    }


    func testExternalReplacementAndTruncationCannotReuseAnOldPrefix() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-hoot-replaced-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("chat.json")
        let store = try BackendHootChatStore(file: file, retainAllHistory: true)
        let event = HootChatEvent(conversationID: "seed", turnID: "turn", sequence: 1, provider: .claude,
                                 record: .text(.message, id: "m", String(repeating: "original ", count: 1_000)), at: 1_000)
        try await store.seedForkHistory([event])
        try Data("foreign".utf8).write(to: file, options: .atomic)
        try await store.seedSessionConversation("replacement-save")
        var saved = try BackendHootChatStore.readHistory(file: file, provider: .claude)
        XCTAssertEqual(saved.events.map(\.record), [event.record])
        XCTAssertEqual(saved.sessionID, "replacement-save")
        let writer = try FileHandle(forWritingTo: file)
        try writer.truncate(atOffset: 3)
        try writer.close()
        try await store.adoptClaudeMessageIDs(["m": "provider-m"])
        saved = try BackendHootChatStore.readHistory(file: file, provider: .claude)
        XCTAssertEqual(saved.events.count, 1)
        XCTAssertEqual(saved.events[0].record.value["text"].string, event.record.value["text"].string)
        XCTAssertEqual(saved.events[0].record.value["providerMessageId"].string, "provider-m")
    }

}
