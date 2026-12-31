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

    private func aliasFolder(_ root: String) throws -> URL {
        let url = URL(fileURLWithPath: root + "/L8FirstRun-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func assertFolderLinkRefused(under root: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let home = try aliasFolder(root), plain = home.appendingPathComponent("plain"), linked = home.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        try Data(his.utf8).write(to: plain.appendingPathComponent(".claude.json"))
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: plain)
        let result = BackendClaudeFirstRun.ensureOnboarded(configDirectory: linked.path, home: home.path)
        XCTAssertTrue(result?.contains("not a regular file in a plain folder") == true, result ?? "", file: file, line: line)
        XCTAssertEqual(try String(contentsOf: plain.appendingPathComponent(".claude.json"), encoding: .utf8), his, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plain.appendingPathComponent("settings.json").path), file: file, line: line)
    }

    func testUserFolderLinkUnderTmpIsRefused() throws {
        try assertFolderLinkRefused(under: "/tmp")
    }

    func testUserFolderLinkUnderVarIsRefused() throws {
        try assertFolderLinkRefused(under: "/var/tmp")
    }

    private func assertLinkThenParentRefused(in home: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        // Reviewer's counterexample: link -> other/child, with both lexical and physical plain folders.
        let plain = home.appendingPathComponent("plain"), other = home.appendingPathComponent("other/plain")
        let child = home.appendingPathComponent("other/child")
        for directory in [plain, other, child] { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        for directory in [plain, other] {
            try Data(his.utf8).write(to: directory.appendingPathComponent(".claude.json"))
            try Data("{}".utf8).write(to: directory.appendingPathComponent("settings.json"))
        }
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent("link"), withDestinationURL: child)
        let supplied = home.path + "/link/../plain"
        let result = BackendClaudeFirstRun.ensureOnboarded(configDirectory: supplied, home: home.path)
        XCTAssertTrue(result?.contains("not a regular file in a plain folder") == true, result ?? "", file: file, line: line)
        for directory in [plain, other] {
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent(".claude.json"), encoding: .utf8), his, file: file, line: line)
            XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("settings.json"), encoding: .utf8), "{}", file: file, line: line)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path).sorted(), [".claude.json", "settings.json"], file: file, line: line)
    }

    func testReviewerTmpLinkThenParentCounterexampleIsRefused() throws {
        try assertLinkThenParentRefused(in: aliasFolder("/tmp"))
    }

    func testVarLinkThenParentIsRefused() throws {
        try assertLinkThenParentRefused(in: aliasFolder("/var/tmp"))
    }

    func testLinkThenParentOutsideTheTwoAliasRootsIsRefused() throws {
        try assertLinkThenParentRefused(in: folder())
    }

    func testParentBetweenOrdinaryFoldersIsRefusedWithoutWriting() throws {
        let home = try folder(), plain = home.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("ordinary"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        try Data(his.utf8).write(to: plain.appendingPathComponent(".claude.json"))
        let result = BackendClaudeFirstRun.ensureOnboarded(configDirectory: home.path + "/ordinary/../plain", home: home.path)
        XCTAssertTrue(result?.contains("not a regular file in a plain folder") == true, result ?? "")
        XCTAssertEqual(try String(contentsOf: plain.appendingPathComponent(".claude.json"), encoding: .utf8), his)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: plain.path), [".claude.json"])
    }

    func testTrailingSlashPreservesOrdinaryPreparationAndLinkRefusal() throws {
        let home = try folder(), plain = home.appendingPathComponent("plain"), linked = home.appendingPathComponent("link")
        let prepared = BackendClaudeFirstRun.ensureOnboarded(configDirectory: plain.path + "/", home: home.path)
        XCTAssertTrue(prepared?.contains("setup prepared") == true, prepared ?? "")
        let before = try Data(contentsOf: plain.appendingPathComponent(".claude.json"))
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: plain)
        let refused = BackendClaudeFirstRun.ensureOnboarded(configDirectory: linked.path + "/", home: home.path)
        XCTAssertTrue(refused?.contains("not a regular file in a plain folder") == true, refused ?? "")
        XCTAssertEqual(try Data(contentsOf: plain.appendingPathComponent(".claude.json")), before)
    }

    private func assertOrdinaryAliasPrepares(_ root: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let home = try aliasFolder(root), config = home.appendingPathComponent("plain")
        let prepared = BackendClaudeFirstRun.ensureOnboarded(configDirectory: config.path, home: home.path)
        XCTAssertTrue(prepared?.contains("setup prepared") == true, prepared ?? "", file: file, line: line)
        let value = try JSONSerialization.jsonObject(with: Data(contentsOf: config.appendingPathComponent(".claude.json"))) as? [String: Any]
        XCTAssertEqual(value?["hasCompletedOnboarding"] as? Bool, true, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: config.appendingPathComponent("settings.json").path), file: file, line: line)
        XCTAssertNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: config.path, home: home.path), file: file, line: line)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: config.path).sorted(), [".claude.json", "settings.json"], file: file, line: line)
    }

    func testOrdinaryTmpAliasStillPreparesBothSettingsFiles() throws {
        try assertOrdinaryAliasPrepares("/tmp")
    }

    func testOrdinaryVarAliasStillPreparesBothSettingsFiles() throws {
        try assertOrdinaryAliasPrepares("/var/tmp")
    }

    /// 31 Dec: the app's own data folder may lie behind a link; an account folder below it that is a link may not.
    func testAccountFolderInADataFolderBehindALinkIsPreparedAndAnInnerLinkRefused() throws {
        let home = try folder(), kept = try folder(), outside = try folder()
        let data = home.appendingPathComponent("Library/Application Support/terminaldeck")
        try FileManager.default.createDirectory(at: data.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: data, withDestinationURL: kept)
        let prepared = BackendClaudeFirstRun.ensureOnboarded(configDirectory: data.path + "/account-logins/a", home: home.path)
        XCTAssertTrue(prepared?.contains("setup prepared") == true, prepared ?? "")
        for name in [".claude.json", "settings.json"] { XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path + "/account-logins/a/" + name), name) }
        try FileManager.default.createSymbolicLink(atPath: kept.path + "/account-logins/b", withDestinationPath: outside.path)
        for path in ["/account-logins/b", "/account-logins/b/../a"] {
            let refused = BackendClaudeFirstRun.ensureOnboarded(configDirectory: data.path + path, home: home.path)
            XCTAssertTrue(refused?.contains("not a regular file in a plain folder") == true, refused ?? "")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }

    func testHomeBehindALinkIsPrepared() throws {
        let root = try folder(), real = root.appendingPathComponent("real"), home = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home, withDestinationURL: real)
        try Data(his.utf8).write(to: real.appendingPathComponent(".claude.json"))
        let prepared = BackendClaudeFirstRun.ensureOnboarded(configDirectory: nil, home: home.path)
        XCTAssertTrue(prepared?.contains("setup prepared") == true, prepared ?? "")
        XCTAssertTrue(try String(contentsOf: real.appendingPathComponent(".claude.json"), encoding: .utf8).contains("\"hasCompletedOnboarding\": true"))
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
