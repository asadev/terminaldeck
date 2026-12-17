import AppKit
import SwiftUI
import XCTest
import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@MainActor
final class CloudReleasedProgressUITests: XCTestCase {
  private func snapshot() throws -> CloudAccountSnapshot {
    var snapshot = CloudAccountSnapshot(phase: .signedIn, gate: .init(features: ["cloud"], storageEntitled: true),
      cloudHead: .init(4), fetched: .init(4))
    snapshot.placement = [try .init(kind: .memory, here: 42, coming: 3),
      try .init(kind: .seats, here: 8, complete: true), try .init(kind: .rules, here: 12, waiting: 2)]
    return snapshot
  }

  /// 28 Nov: every kind has its owner's count; one is still arriving and SSH has nothing to bring.
  private func everyKind() throws -> CloudAccountSnapshot {
    var snapshot = try snapshot()
    snapshot.placement = try CloudReleasedProgress.Kind.allCases.enumerated().map { index, kind in
      switch kind {
      case .ssh: try .init(kind: kind, here: 0, complete: true)
      case .code: try .init(kind: kind, here: 3, coming: 1, complete: true)
      default: try .init(kind: kind, here: Int64(index + 1), complete: true)
      }
    }
    return snapshot
  }

  func testExistingStatusAndToolReadTheSameReleasedMeasurementsWithV2Absent() throws {
    let account = NativeCloudAccount()
    account.fixtureSnapshot(try snapshot(), memoryIncluded: true)
    let model = NativeCloudStatusLineModel(account: account)
    let rows = try XCTUnwrap(NativeCloudOverview.placement(model: account))
    XCTAssertEqual(rows.count, 17)
    XCTAssertEqual(rows.first?.text, "42 here · at least 3 still coming")
    XCTAssertEqual(rows[1].state, .here)
    XCTAssertEqual(model.current().text, "Some things are still coming to this Mac")
    XCTAssertEqual(model.wire()["placement"], .array(rows.map(\.wireValue)))
    XCTAssertEqual(model.wire()["statusLine"]["line"], .string(model.current().text))
    XCTAssertNil(NativeArrivalStore().model)
  }

  func testSignOutDropsAllAccountMeasurementsAndFreshSignInDoesNotReuseThem() throws {
    let account = NativeCloudAccount()
    account.fixtureSnapshot(try snapshot())
    XCTAssertEqual(NativeCloudOverview.placement(model: account)?.count, 17)
    account.fixtureSnapshot(.signedOut)
    XCTAssertNil(NativeCloudOverview.placement(model: account))
    XCTAssertEqual(NativeCloudStatusLineModel(account: account).wire()["placement"], .missing)
    account.fixtureSnapshot(.init(phase: .signedIn, gate: .init(features: ["cloud"], storageEntitled: true)))
    XCTAssertNil(NativeCloudOverview.placement(model: account))
  }

  func testProjectFoldersFollowTheReleasedInstructionFilesSwitchAndCloudOffHidesCounts() throws {
    let account = NativeCloudAccount()
    account.fixtureSnapshot(try snapshot(), memoryIncluded: true)
    let rows = try XCTUnwrap(NativeCloudOverview.placement(model: account, choices: .init(off: [.instructionFiles])))
    XCTAssertEqual(rows.first { $0.kind == .projectFolders }?.state, .off)
    XCTAssertEqual(rows.first { $0.kind == .rules }?.state, .off)
    XCTAssertEqual(rows.first { $0.kind == .seats }?.state, .here)
    account.fixtureSnapshot(try snapshot(), memoryIncluded: false)
    XCTAssertTrue(try XCTUnwrap(NativeCloudOverview.placement(model: account)).allSatisfy { $0.state == .off && $0.measurement == nil })
  }

  func testOffscreenStatusDetailsBothThemesAndNarrowWidth() throws {
    let account = NativeCloudAccount()
    account.fixtureSnapshot(try everyKind(), memoryIncluded: true)
    let rows = try XCTUnwrap(NativeCloudOverview.placement(model: account))
    let model = NativeCloudStatusLineModel(account: account)
    let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    XCTAssertEqual(rows.first { $0.kind == .code }?.text, "3 here · 1 still coming")
    XCTAssertEqual(rows.first { $0.kind == .ssh }?.text, "Nothing to bring")
    XCTAssertEqual(rows.filter { $0.state == .coming }.map(\.kind), [.code])
    let output = package.appendingPathComponent("../../evidence/arrive-fix-progress/visual").standardizedFileURL
    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    for dark in [false, true] {
      for width in [360.0, 640.0] {
        let content = VStack(alignment: .leading, spacing: DeckTokens.Spacing.s8) {
          Text("Cloud").font(.title2)
          NativeCloudSettingsStatusRow(line: model.current(), detailsOpen: true, open: {}) {
            Button("Sync now") {}
          }
          NativeCloudPlacementDetails(rows: rows).padding(.horizontal, DeckTokens.Spacing.s8)
        }
        .padding(DeckTokens.Spacing.s16)
        .frame(width: width, alignment: .topLeading)
        .background(DeckTokens.frame)
        .environment(\.colorScheme, dark ? .dark : .light)
        let host = NSHostingView(rootView: content)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        XCTAssertGreaterThan(size.height, 400)
        XCTAssertEqual(size.width, width, accuracy: 1)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to:
          output.appendingPathComponent("cloud-progress-\(Int(width))-\(dark ? "dark" : "light").png"))
      }
    }
  }
}
