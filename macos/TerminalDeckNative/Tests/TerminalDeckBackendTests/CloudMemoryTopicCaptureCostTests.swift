import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("Cloud memory: a topic save captures that topic, not the owner's folder")
struct CloudMemoryTopicCaptureCostTests {
    @Test func updatingAndClosingATopicExamineOneFile() async throws {
        let f = try CloudBrainMemoryFixture()
        defer { try? FileManager.default.removeItem(at: f.base) }
        try await f.seed()
        for number in 0..<40 { try f.write("hoot/notes/other-\(number).md", "# Another note\n") }
        try await f.activate("I01")
        let topic = try await f.store.updateTopic(.hoot, title: "Load probe", body: "First")
        #expect(await f.store.cloudFilesExamined == 1)
        _ = try await f.store.updateTopic(.hoot, title: "Load probe", body: "Second")
        #expect(await f.store.cloudFilesExamined == 1)
        _ = try await f.store.setTopic(.hoot, id: topic.id, open: false)
        #expect(await f.store.cloudFilesExamined == 1)
        let keys = try await f.store.cloudFixtureJournalRows("I01")
        #expect(keys.filter { $0 == "file/hoot/topics/" + topic.id + ".md" }.count == 3)
        #expect(!keys.contains { $0.hasPrefix("file/hoot/notes/other-") })
        await f.close()
    }
}
