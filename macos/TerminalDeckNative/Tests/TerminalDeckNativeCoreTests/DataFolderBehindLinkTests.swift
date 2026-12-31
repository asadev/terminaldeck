import XCTest
import Foundation
@testable import TerminalDeckNativeCore

/// 31 Dec (his point 6): the app starts when its data folder, or the home folder around it, lies behind a folder link.
final class DataFolderBehindLinkTests: XCTestCase {
    private let files = FileManager.default
    private func folder(_ base: String = "/private/tmp") throws -> URL {
        let root = URL(fileURLWithPath: base + "/LinkStart-" + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func configuration(_ support: URL, custom: String? = nil) -> EngineConfiguration {
        // Any existing resources folder names the app's own data folder; whether its pages are complete does not matter here.
        EngineConfiguration.resolve(environment: custom.map { [EngineConfiguration.dataEnvironmentKey: $0] } ?? [:],
                                    applicationSupport: support, resources: support)
    }

    func testDataFolderBehindALinkIsUsedByItsRealPlaceAndMigrates() throws {
        let root = try folder(), support = root.appendingPathComponent("support"), kept = root.appendingPathComponent("disk/kept")
        for one in [support, kept.appendingPathComponent("copilot")] { try files.createDirectory(at: one, withIntermediateDirectories: true) }
        try Data("old".utf8).write(to: kept.appendingPathComponent("copilot/one"))
        try files.createSymbolicLink(at: support.appendingPathComponent("terminaldeck"), withDestinationURL: kept)
        let data = configuration(support).dataRoot
        XCTAssertEqual(data.path, kept.path)
        _ = try RNMHootDataMigration(dataRoot: data).prepareForLaunch()
        XCTAssertEqual(try String(contentsOf: kept.appendingPathComponent("hoot/one"), encoding: .utf8), "old")
    }

    func testHomeBehindALinkStartsAlsoBeforeTheDataFolderExists() throws {
        let root = try folder(), real = root.appendingPathComponent("disk/home"), home = root.appendingPathComponent("home")
        try files.createDirectory(at: real.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: home, withDestinationURL: real)
        let data = configuration(home.appendingPathComponent("Library/Application Support")).dataRoot
        XCTAssertEqual(data.path, real.path + "/Library/Application Support/terminaldeck")
        _ = try RNMHootDataMigration(dataRoot: data).prepareForLaunch()
        XCTAssertTrue(files.fileExists(atPath: data.path))
    }

    func testTheSystemAliasSeenOn31DecemberStarts() throws {
        let root = try folder("/tmp")
        let data = configuration(root).dataRoot
        XCTAssertEqual(data.path, root.path + "/terminaldeck", "no link of the person's own: the same text")
        _ = try RNMHootDataMigration(dataRoot: data).prepareForLaunch()
    }

    func testAnOrdinaryFolderKeepsItsExactText() throws {
        let root = try folder()
        XCTAssertEqual(configuration(root).dataRoot, root.appendingPathComponent("terminaldeck", isDirectory: true))
    }

    func testALinkInsideTheDataFolderIsStillRefused() throws {
        let root = try folder(), support = root.appendingPathComponent("support"), kept = root.appendingPathComponent("kept")
        let outside = root.appendingPathComponent("outside")
        for one in [support, kept, outside] { try files.createDirectory(at: one, withIntermediateDirectories: true) }
        try Data("his".utf8).write(to: outside.appendingPathComponent("file"))
        try files.createSymbolicLink(at: support.appendingPathComponent("terminaldeck"), withDestinationURL: kept)
        try files.createSymbolicLink(at: kept.appendingPathComponent("copilot"), withDestinationURL: outside)
        XCTAssertThrowsError(try RNMHootDataMigration(dataRoot: configuration(support).dataRoot).prepareForLaunch())
        XCTAssertEqual(try files.contentsOfDirectory(atPath: outside.path), ["file"])
    }

    func testALinkThatLeadsNowhereMakesNothing() throws {
        let root = try folder(), gone = root.appendingPathComponent("disk-not-connected")
        let link = root.appendingPathComponent("terminaldeck")
        try files.createSymbolicLink(at: link, withDestinationURL: gone)
        let data = configuration(root).dataRoot
        XCTAssertEqual(data.path, link.path)
        XCTAssertThrowsError(try RNMHootDataMigration(dataRoot: data).prepareForLaunch())
        XCTAssertFalse(files.fileExists(atPath: gone.path))
    }

    func testPlainBelowTheDataFolder() throws {
        let root = try folder(), kept = root.appendingPathComponent("kept"), link = root.appendingPathComponent("link")
        let outside = root.appendingPathComponent("outside")
        for one in [kept.appendingPathComponent("account-logins/a"), outside] { try files.createDirectory(at: one, withIntermediateDirectories: true) }
        try files.createSymbolicLink(at: link, withDestinationURL: kept)
        try files.createSymbolicLink(at: kept.appendingPathComponent("account-logins/b"), withDestinationURL: outside)
        XCTAssertTrue(ArrivalNativeSystemPath.plain(link.path + "/account-logins/a", below: kept.path))
        XCTAssertTrue(ArrivalNativeSystemPath.plain(kept.path + "/account-logins/a", below: link.path))
        XCTAssertTrue(ArrivalNativeSystemPath.plain(link.path + "/account-logins/new", below: kept.path))
        XCTAssertFalse(ArrivalNativeSystemPath.plain(link.path + "/account-logins/b", below: kept.path))
        XCTAssertFalse(ArrivalNativeSystemPath.plain(link.path + "/account-logins/../account-logins/a", below: kept.path))
        XCTAssertFalse(ArrivalNativeSystemPath.plain(outside.path, below: kept.path))
        XCTAssertFalse(ArrivalNativeSystemPath.plain(kept.path, below: kept.path))
    }
}
