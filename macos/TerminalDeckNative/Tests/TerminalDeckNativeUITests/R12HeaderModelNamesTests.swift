import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@MainActor
final class R12HeaderModelNamesTests: XCTestCase {
    func testRunningNameIsFirstAndTickedWithoutFrozenVersions() {
        let reading = TerminalControlReading(value: "claude-opus-5-5", label: "Opus 5.5", source: "transcript")
        let rows = NativeSessionControlsState.modelOptions(provider: "claude", reading: reading,
            extras: [.init(id: "claude-fable-5-2", label: "Fable 5.2")])
        XCTAssertEqual(rows.first?.label, "Opus 5.5")
        XCTAssertEqual(rows.filter { TerminalControlCatalog.isCurrent(reading, $0) }.count, 1)
        XCTAssertTrue(rows.contains { $0.label == "Fable 5.2" })
        XCTAssertFalse(rows.contains { $0.label == "Opus 5" || $0.label == "Fable 5" })
        XCTAssertTrue(rows.allSatisfy { $0.hint == nil })
        let screen = TerminalControlReading(value: "Opus 5.5", label: "Opus 5.5", source: "screen")
        let afterClick = NativeSessionControlsState.modelOptions(provider: "claude", reading: screen,
            extras: [.init(id: "claude-opus-5-5", label: "Opus 5.5")])
        XCTAssertEqual(afterClick.filter { TerminalControlCatalog.isCurrent(screen, $0) }.count, 1)
    }

    func testProviderModelNamesAndShortUsageWords() {
        for (id, name) in [("claude-opus-5-5", "Opus 5.5"), ("gpt-5.5-codex", "GPT-5.5 Codex"), ("gemini-2.5-pro", "Gemini 2.5 Pro")] {
            XCTAssertEqual(NativeLandingModels.name(id), name)
        }
        XCTAssertEqual(TerminalControlCatalog.shortModelLabel("Opus 5.5 1M"), "Opus 5.5 1M")
        XCTAssertEqual(TerminalControlCatalog.shortModelLabel("Opus 5.5 with 1M context"), "Opus 5.5 1M")
        XCTAssertEqual(DeckUsageWords.name("Current week (all models)"), "Weekly")
        XCTAssertEqual(DeckUsageWords.name("Current week (Fable)"), "Weekly · Fable")
    }
}
