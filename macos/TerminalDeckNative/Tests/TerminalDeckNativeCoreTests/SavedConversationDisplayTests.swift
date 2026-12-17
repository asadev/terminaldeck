import XCTest
@testable import TerminalDeckNativeCore

final class SavedConversationDisplayTests: XCTestCase {
  func testR3BrowserShowsHisWordsAndBrowserPicture() {
    let input = "filter does not fit this row it should be in the toolbar [browser screenshot of http://localhost:3015/s/x20-HXLorCtYBkLmF7jfcK9-: /Users/quinnx/Library/Application Support/terminaldeck/browser-screenshots/marked-A519C2D8-F31B-45CE-901A-5D36F208CE11.png (1659 x 899)]"
    XCTAssertEqual(SavedConversationDisplay.parts(input), [
      .text("filter does not fit this row it should be in the toolbar"),
      .picture(label: "Browser picture", path: "/Users/quinnx/Library/Application Support/terminaldeck/browser-screenshots/marked-A519C2D8-F31B-45CE-901A-5D36F208CE11.png")])
  }

  func testR3BothDiagnosticsShowNothingAndDoNotCutSurroundingWords() {
    for stop in ["null", "tool_use"] {
      let input = "[ede_diagnostic] result_type=user last_content_type=n/a stop_reason=\(stop)"
      XCTAssertEqual(SavedConversationDisplay.parts(input), [])
      XCTAssertEqual(SavedConversationDisplay.parts("Before\n\(input)\nAfter"), [.text("Before\nAfter")])
    }
    XCTAssertEqual(SavedConversationDisplay.parts("[system] internal line\n[provider_diagnostic] details\nKeep my words"), [.text("Keep my words")])
  }

  func testR3SimulatorShowsSimulatorPicture() {
    let input = "[iOS Simulator screenshot of \"Test Phone\": /Users/quinnx/Pictures/Terminal Deck/Test-Phone-20261021-083154-annotated.png (1206 x 2622)]"
    XCTAssertEqual(SavedConversationDisplay.parts(input), [.picture(label: "Simulator picture", path: "/Users/quinnx/Pictures/Terminal Deck/Test-Phone-20261021-083154-annotated.png")])
  }

  func testR3AnnotationShowsMarkedChipAndOnlyHisWords() {
    let input = "[Annotate: 1 marked element on the page http://localhost:3052/readers/catalogue/…?area=North+Hill&place=2003478 titled \"Fable — City readers\"; picture with the numbered markers: /Users/quinnx/Pictures/Terminal Deck/Fable-City-readers-20261023-031624-annotated.png (1600 x 841)] #1 <button> \"Choose filters\" (selector body > main > div > div > div:nth-of-type(2) > section:nth-of-type(2) > div:nth-of-type(1) > button:nth-of-type(2)) at 96% across, 59% down, 2% x 3%. What should change: move it beside the label on the left"
    XCTAssertEqual(SavedConversationDisplay.parts(input), [.marked, .text("move it beside the label on the left")])
    let longWords = String(repeating: "Keep [my words] exactly. ", count: 1_000)
    XCTAssertEqual(SavedConversationDisplay.parts(input + "\n" + longWords).last,
      .text("move it beside the label on the left\n" + longWords.trimmingCharacters(in: .whitespaces)))
  }

  func testR3RestartShowsOnceAcrossRowsAndWithinOneMessage() {
    let notice = "Hoot stopped unexpectedly and is starting again."
    XCTAssertEqual(SavedConversationDisplay.visibleIndices([notice, notice]), [0])
    XCTAssertEqual(SavedConversationDisplay.parts(notice + "\n" + notice), [.text(notice)])
    XCTAssertEqual(SavedConversationDisplay.visibleIndices([notice, "[ede_diagnostic] hidden", notice, "My next message", notice]), [0, 3, 4])
  }

  func testOrdinarySquareBracketsSurviveUntouched() {
    for message in ["Please keep [draft] beside [published].", "Use array[index] and [1, 2, 3]; do not cut my words."] {
      XCTAssertEqual(SavedConversationDisplay.parts(message), [.text(message)])
    }
    XCTAssertEqual(SavedConversationDisplay.parts("Before [desktop screenshot of workspace: /tmp/a picture.png (40 x 60)] after"),
      [.text("Before"), .picture(label: "Picture", path: "/tmp/a picture.png"), .text("after")])
  }
}
