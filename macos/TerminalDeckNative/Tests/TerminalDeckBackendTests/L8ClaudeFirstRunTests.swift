import Foundation
import XCTest
@testable import TerminalDeckBackend

/// L8 (11 Oct): an app-started Claude session never opens on Claude Code's first-run screen, and the person's
/// config file loses nothing: named setup fields change by minimal structural text edits.
final class L8ClaudeFirstRunTests: XCTestCase {
    func testTheRunnerRefusesTheRealHomeBeforeAnyPreparation() {
        let real = NSHomeDirectory()
        XCTAssertFalse(BackendClaudeFirstRun.permitsTestPreparation(configDirectory: nil, home: real, testProcess: true, realHome: real))
        XCTAssertFalse(BackendClaudeFirstRun.permitsTestPreparation(configDirectory: real + "/.claude", home: "/pretend", testProcess: true, realHome: real))
        XCTAssertTrue(BackendClaudeFirstRun.permitsTestPreparation(configDirectory: "/pretend/.claude", home: real, testProcess: true, realHome: real))
        XCTAssertTrue(BackendClaudeFirstRun.permitsTestPreparation(configDirectory: nil, home: real, testProcess: false, realHome: real), "the real app is unchanged")
        XCTAssertEqual(BackendClaudeFirstRun.ensureOnboarded(configDirectory: nil, home: real),
            "Claude Code setup was left alone: a test must use its own pretend home.")
    }
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("L8FirstRun-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
    private let his = """
    {
      "numStartups": 412,
      "theme": "dark",
      "hasCompletedOnboarding": false,
      "projects": {
        "/Users/x/p": { "hasCompletedProjectOnboarding": true, "hasTrustDialogAccepted": true, "lastCost": 1.2500 }
      },
      "oauthAccount": { "emailAddress": "a@b.c" }
    }

    """

    func testSystemTemporaryAliasesWorkButAUserFolderLinkIsStillRefused() throws {
        let home = try folder(), config = home.appendingPathComponent("plain")
        let prepared = BackendClaudeFirstRun.ensureOnboarded(configDirectory: config.path, home: home.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: config.appendingPathComponent("settings.json").path), prepared ?? "")
        let linked = home.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: config)
        XCTAssertTrue(BackendClaudeFirstRun.ensureOnboarded(configDirectory: linked.path, home: home.path)?.contains("not a regular file in a plain folder") == true)
    }

    func testOnlyTheOneFlagChangesByteForByteInThePersonsOwnFile() throws {
        let home = try folder(), file = home.appendingPathComponent(".claude.json")
        try Data(his.utf8).write(to: file); try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let line = BackendClaudeFirstRun.ensureOnboarded(configDirectory: nil, home: home.path)
        XCTAssertTrue(line?.contains("setup prepared") == true, line ?? "")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), his.replacingOccurrences(of: "\"hasCompletedOnboarding\": false", with: "\"hasCompletedOnboarding\": true"))
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: nil, home: home.path), "nothing to do the second time")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), [".claude.json"], "no temporary file left")
    }

    func testAMissingKeyIsAddedAndNothingElseMoves() throws {
        let home = try folder(), file = home.appendingPathComponent(".claude.json")
        try Data("{\"numStartups\":3,\"theme\":\"light\"}".utf8).write(to: file)
        XCTAssertNotNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: nil, home: home.path))
        let value = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        XCTAssertEqual(value?["hasCompletedOnboarding"] as? Bool, true); XCTAssertEqual(value?["numStartups"] as? Int, 3); XCTAssertEqual(value?["theme"] as? String, "light")
    }

    func testThePersonsFileIsNeverCreatedButAnAppKeptLoginFolderIs() throws {
        let home = try folder()
        XCTAssertNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: nil, home: home.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude.json").path))
        let kept = home.appendingPathComponent("profiles/work")
        XCTAssertNotNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: kept.path, home: home.path))
        let value = try JSONSerialization.jsonObject(with: Data(contentsOf: kept.appendingPathComponent(".claude.json"))) as? [String: Any]
        XCTAssertEqual(value?["hasCompletedOnboarding"] as? Bool, true)
    }

    func testLeftAloneWhileClaudeHoldsItsLockOrWhenTheEditWouldTouchAnythingElse() throws {
        let home = try folder(), file = home.appendingPathComponent(".claude.json")
        try Data(his.utf8).write(to: file)
        try Data().write(to: URL(fileURLWithPath: file.path + ".lock"))
        XCTAssertTrue(BackendClaudeFirstRun.ensureOnboarded(configDirectory: nil, home: home.path)?.contains("left alone") == true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), his)
        try FileManager.default.removeItem(atPath: file.path + ".lock")
        // A same-named nested field is unrelated; add the root field without changing that nested byte.
        let nested = "{\"a\":{\"hasCompletedOnboarding\":false}}"
        try Data(nested.utf8).write(to: file)
        XCTAssertTrue(BackendClaudeFirstRun.ensureOnboarded(configDirectory: nil, home: home.path)?.contains("setup prepared") == true)
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("\"a\":{\"hasCompletedOnboarding\":false}"))
        try Data("not json".utf8).write(to: file)
        XCTAssertTrue(BackendClaudeFirstRun.ensureOnboarded(configDirectory: nil, home: home.path)?.contains("left alone") == true)
    }
}
