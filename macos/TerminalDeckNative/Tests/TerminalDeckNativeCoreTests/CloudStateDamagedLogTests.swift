import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// 13 Dec (MacBook): each setup step keeps its own line (the project folders step's "unavailable" was folded into the
/// instruction files' line and never showed), and a damaged file is named, without another request's refusal.
final class CloudStateDamagedLogTests: XCTestCase {
  func testEachSetupStepKeepsItsLineAndADamagedFileIsNamed() {
    let diagnostics = CloudSyncDiagnostics()
    final class Lines: @unchecked Sendable { var all: [String] = []; var clock: Int64 = 1_000_000 }
    let lines = Lines()
    diagnostics.setClock { lines.clock }
    diagnostics.setSink { lines.all.append($0) }
    diagnostics.reportStep("AI instruction files", CloudFailure.unavailable)
    lines.clock += 2_000
    diagnostics.reportStep("project folders", CloudFailure.unavailable)
    // The sync core's own line for the same failure passing up is still one line, not two.
    lines.clock += 1_000
    diagnostics.report("send", CloudFailure.unavailable)
    XCTAssertEqual(lines.all, ["cloud sync: Cloud setup on this Mac (AI instruction files) failed: unavailable",
                               "cloud sync: Cloud setup on this Mac (project folders) failed: unavailable"])
    // A fetch refused a moment earlier: that 404 is not written on the damaged file's line.
    lines.clock += 10_000
    diagnostics.noteRefusal(method: "GET", url: URL(string: "https://cloud.test/v1/transfers/abc")!, status: 404, code: nil)
    diagnostics.reportStep("AI instruction files", CloudStateDamaged(path: "/x/cloud/s/boot-files/boot.db", code: 11))
    XCTAssertEqual(lines.all.last, "cloud sync: Cloud setup on this Mac (AI instruction files) failed: damaged file boot-files/boot.db (sqlite 11)")
    // Not handled (review D1): the page says the part is stopped, not that it starts again.
    XCTAssertEqual(diagnostics.lastReason, CloudSyncDiagnostics.stoppedReason)
    // A set-aside that worked: its own log line, and the page says so until the next step ends well.
    diagnostics.setAside("AI instruction files: damaged file boot-files/boot.db (sqlite 11); its folder was set aside as x")
    XCTAssertEqual(lines.all.last, "cloud sync: AI instruction files: damaged file boot-files/boot.db (sqlite 11); its folder was set aside as x")
    XCTAssertEqual(diagnostics.lastReason, CloudSyncDiagnostics.setAsideReason)
    diagnostics.succeeded()
    XCTAssertNil(diagnostics.lastReason)
  }
}
