import Foundation
import XCTest
@testable import TerminalDeckBackend

/// Source-only lane: these fixtures use a new pretend home each time. No AI process, login, Keychain
/// access or real account folder is needed. The joiner runs this class once with the other touched classes.
final class Fin31ClaudeFirstRunTests: XCTestCase {
    func testOldExecOwnerKeepsOrdinaryAuthenticationAndChosenArguments() throws {
        let (root, _, environment) = try account()
        let arguments = ["--permission-mode", "auto", "--settings", "{\"hooks\":{}}"]
        let old = try BackendClaudeFirstRun.terminalArguments(arguments, environment: environment,
            automatic: true, execSupportsHelper: false)
        XCTAssertEqual(old.arguments, arguments)
        XCTAssertFalse(old.usesHelper)
        var launch = environment
        launch[BackendAPIAccountEnvironment.claudeTerminalHelper] = old.usesHelper ? "1" : "0"
        let expanded = try BackendAPIAccountEnvironment.expand(launch, command: "/fixture/claude", readKey: { _ in "invented-credential" })
        XCTAssertEqual(expanded.values["ANTHROPIC_API_KEY"], "invented-credential")
        XCTAssertNil(expanded.values[BackendAPIAccountEnvironment.claudeHelperVariable])
        let current = try BackendClaudeFirstRun.terminalArguments(arguments, environment: environment,
            automatic: true, execSupportsHelper: true)
        XCTAssertTrue(current.usesHelper)
        XCTAssertEqual(try settings(current.arguments)["apiKeyHelper"] as? String,
            "/usr/bin/printenv " + BackendAPIAccountEnvironment.claudeHelperVariable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    func testAnOldHostHelloOmitsHelperSupportAndTheNewHostCanAdvertiseIt() throws {
        let old = Data("{\"protocolVersion\":2,\"hostVersion\":\"0.23.7.36\",\"hostPID\":1,\"instance\":\"00000000-0000-0000-0000-000000000001\"}".utf8)
        var hello = try JSONDecoder().decode(BackendHOSTProtocol.Hello.self, from: old)
        XCTAssertNil(hello.claudeTerminalHelper)
        hello.claudeTerminalHelper = 1
        let current = try JSONDecoder().decode(BackendHOSTProtocol.Hello.self, from: JSONEncoder().encode(hello))
        XCTAssertEqual(current.claudeTerminalHelper, 1)
        let manager = BackendPTYManager(inheritedEnvironment: [:]) { _ in }
        XCTAssertTrue(manager.supportsClaudeTerminalHelper, "an in-process exec owner has the current implementation")
    }
    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fin31-claude-" + UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func read(_ file: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }
    private func quote(_ string: String) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: string, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
    }
    private func account(_ kind: BackendAPIAccountRecord.Kind = .anthropic) throws -> (URL, BackendAPIAccountRecord, [String: String]) {
        let root = try folder(), home = root.appendingPathComponent("account-logins/fixture")
        let profile = BackendAccountProfile(id: "api-key-" + String(repeating: "c", count: 24), name: "Fixture", provider: kind.provider,
            configDir: home.path, system: false, color: "--accent", createdAt: 0)
        let record = try BackendAPIAccountRecord(profile: profile, appName: "First Run Fixture", kind: kind, baseURL: nil, model: nil)
        try record.save()
        return (root, record, BackendAPIAccountEnvironment.reference(record))
    }
    private func settings(_ arguments: [String]) throws -> [String: Any] {
        let index = try XCTUnwrap(arguments.firstIndex(of: "--settings"))
        let value = arguments[index + 1]
        let data = value.hasPrefix("{") ? Data(value.utf8) : try Data(contentsOf: URL(fileURLWithPath: value))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testFreshAccountPreparesItsThemeAndOnlyTheExactSelectedFolder() throws {
        let root = try folder(), home = root.appendingPathComponent("kept"), chosen = root.appendingPathComponent("work/chosen")
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        XCTAssertNotNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: home.path, home: root.path,
            selectedFolder: chosen.path + "/./", automatic: true))
        let config = try read(home.appendingPathComponent(".claude.json"))
        XCTAssertEqual(config["hasCompletedOnboarding"] as? Bool, true)
        XCTAssertEqual(config["theme"] as? String, "dark")
        let projects = try XCTUnwrap(config["projects"] as? [String: Any])
        XCTAssertEqual(Set(projects.keys), [try BackendClaudeFirstRun.projectKey(chosen.path)])
        XCTAssertNil(projects[root.path]); XCTAssertNil(projects[chosen.deletingLastPathComponent().path])
        let selected = try XCTUnwrap(projects[try BackendClaudeFirstRun.projectKey(chosen.path)] as? [String: Any])
        XCTAssertEqual(selected["hasTrustDialogAccepted"] as? Bool, true)
        let saved = try read(home.appendingPathComponent("settings.json"))
        XCTAssertEqual(saved["tui"] as? String, "default")
        XCTAssertEqual(saved["skipAutoPermissionPrompt"] as? Bool, true)
        XCTAssertNil(saved["permissions"]); XCTAssertNil(saved["apiKeyHelper"])
    }

    func testAllValidThemesStayAndMissingOrInvalidThemesAreFilledAfterOnboarding() throws {
        let root = try folder()
        for theme in BackendClaudeFirstRun.themes.union(["custom:fixture", "custom:fixture:palette", "future-theme"]) {
            let home = root.appendingPathComponent(theme), file = home.appendingPathComponent(".claude.json")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let before = "{ \"theme\":\(try quote(theme)), \"hasCompletedOnboarding\":true, \"n\":123456789012345678901 }\n"
            try Data(before.utf8).write(to: file)
            try Data("{\"tui\":\"fullscreen\"}".utf8).write(to: home.appendingPathComponent("settings.json"))
            XCTAssertNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: home.path, home: root.path))
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), before)
        }
        for (index, value) in ["null", "false", "3", "\"\""].enumerated() {
            let home = root.appendingPathComponent("invalid-\(index)"), file = home.appendingPathComponent(".claude.json")
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data("{\"hasCompletedOnboarding\":true,\"theme\":\(value)}".utf8).write(to: file)
            XCTAssertNotNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: home.path, home: root.path, theme: "light"))
            XCTAssertEqual(try read(file)["theme"] as? String, "light")
        }
        let missing = root.appendingPathComponent("missing")
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        try Data("{\"hasCompletedOnboarding\":true}".utf8).write(to: missing.appendingPathComponent(".claude.json"))
        XCTAssertNotNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: missing.path, home: root.path))
        XCTAssertEqual(try read(missing.appendingPathComponent(".claude.json"))["theme"] as? String, "dark")
    }

    func testTrustEditKeepsEveryOtherByteIncludingNestedNamesAndLargeNumbers() throws {
        let root = try folder(), chosen = root.appendingPathComponent("work/quoted \"leaf\""), file = root.appendingPathComponent(".claude.json")
        let path = try quote(BackendClaudeFirstRun.projectKey(chosen.path))
        let before = "{ \"hasCompletedOnboarding\":true, \"theme\":\"light\", \"projects\":{\(path):{\"hasTrustDialogAccepted\"  : false,\"cost\":1.2500},\"elsewhere\":{\"hasTrustDialogAccepted\":false}}, \"large\":123456789012345678901, \"nested\":{\"theme\":\"other\"}, \"text\":\"hasTrustDialogAccepted: false\" }\n"
        try Data(before.utf8).write(to: file)
        XCTAssertNotNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path, selectedFolder: chosen.path))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8),
            before.replacingOccurrences(of: "\"hasTrustDialogAccepted\"  : false", with: "\"hasTrustDialogAccepted\"  : true"))
        let settings = try read(root.appendingPathComponent("settings.json"))
        XCTAssertEqual(settings["tui"] as? String, "default")
        XCTAssertNil(settings["skipAutoPermissionPrompt"])
    }

    func testOnlyAnExplicitAutomaticChoiceSetsConsentAndNoModeChanges() throws {
        for mode in ["default", "plan", "auto", "bypassPermissions", "unspecified"] {
            let root = try folder(), file = root.appendingPathComponent("settings.json")
            let before = "{ \"tui\":\"fullscreen\", \"permissions\" : {\"defaultMode\":\"plan\",\"deny\":[\"Read(private)\"]}, \"large\":123456789012345678901, \"skipAutoPermissionPrompt\" : false }\n"
            try Data(before.utf8).write(to: file)
            _ = BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path, selectedFolder: root.path, automatic: mode == "auto")
            let expected = mode == "auto" ? before.replacingOccurrences(of: "\"skipAutoPermissionPrompt\" : false", with: "\"skipAutoPermissionPrompt\" : true") : before
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), expected)
        }
    }

    func testAskAndPlanNeverCreateConsentSettingsOrUndoPreviousConsent() throws {
        let root = try folder(), file = root.appendingPathComponent("settings.json")
        _ = BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path, automatic: false)
        XCTAssertEqual(try read(file)["tui"] as? String, "default")
        XCTAssertNil(try read(file)["skipAutoPermissionPrompt"])
        let before = "{\"tui\":\"default\",\"skipAutoPermissionPrompt\":true,\"permissions\":{\"defaultMode\":\"default\"}}"
        try Data(before.utf8).write(to: file)
        XCTAssertNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path, automatic: false))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), before)
    }

    func testSavedRendererChoicesAndUnrelatedBytesStayExactlyAsTheyWere() throws {
        for renderer in ["fullscreen", "default", "future-renderer"] {
            let root = try folder(), file = root.appendingPathComponent("settings.json")
            let before = "{ \"tui\" : \(try quote(renderer)), \"large\":123456789012345678901, \"nested\":{\"tui\":\"other\"}, \"permissions\":{\"defaultMode\":\"plan\"} }\n"
            try Data(before.utf8).write(to: file)
            _ = BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path, automatic: false)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), before)
            XCTAssertNil(try read(file)["skipAutoPermissionPrompt"])
            XCTAssertNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path, automatic: false))
        }
    }

    func testMissingRendererDoesNotMistakeNestedChoiceForTheAccountChoice() throws {
        let root = try folder(), file = root.appendingPathComponent("settings.json")
        let before = "{ \"nested\":{\"tui\":\"fullscreen\"}, \"large\":123456789012345678901 }\n"
        try Data(before.utf8).write(to: file)
        _ = BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path, automatic: false)
        let after = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(after.contains("\"nested\":{\"tui\":\"fullscreen\"}"))
        XCTAssertTrue(after.contains("123456789012345678901"))
        XCTAssertEqual(try read(file)["tui"] as? String, "default")
        XCTAssertNil(try read(file)["skipAutoPermissionPrompt"])
    }

    func testAChosenAliasTrustsOnlyItsExactTargetAndExplicitHomeIsNotBroadened() throws {
        let root = try folder(), home = root.appendingPathComponent("kept"), target = root.appendingPathComponent("work/child"), alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        _ = BackendClaudeFirstRun.ensureOnboarded(configDirectory: home.path, home: root.path, selectedFolder: alias.path)
        var projects = try XCTUnwrap(try read(home.appendingPathComponent(".claude.json"))["projects"] as? [String: Any])
        XCTAssertEqual(Set(projects.keys), [target.path])
        XCTAssertNil(projects[alias.path]); XCTAssertNil(projects[root.path])
        _ = BackendClaudeFirstRun.ensureOnboarded(configDirectory: home.path, home: root.path, selectedFolder: root.path)
        projects = try XCTUnwrap(try read(home.appendingPathComponent(".claude.json"))["projects"] as? [String: Any])
        XCTAssertEqual(Set(projects.keys), [target.path, root.path])
    }

    func testMalformedAmbiguousAndNonObjectPathsAreLeftWholeWithOneSafeLine() throws {
        for before in ["not json", "[]", "{\"theme\":\"light\",\"theme\":\"dark\"}", "{\"projects\":false}", "{\"hasCompletedOnboarding\":false,\"hasCompletedOnboarding\":false}"] {
            let root = try folder(), file = root.appendingPathComponent(".claude.json")
            try Data(before.utf8).write(to: file)
            let line = BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path, selectedFolder: root.path, automatic: true)
            XCTAssertTrue(line?.contains("left alone") == true)
            XCTAssertFalse(line?.contains("\n") == true); XCTAssertFalse(line?.contains(before) == true)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("settings.json").path))
        }
    }

    func testUnreadableConfigAndBothLocksPreserveFilesAndLeaveNoTemporaryCopy() throws {
        let root = try folder(), config = root.appendingPathComponent(".claude.json"), settings = root.appendingPathComponent("settings.json")
        try Data("{}".utf8).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: config.path)
        XCTAssertTrue(BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path)?.contains("left alone") == true)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "{}")
        try Data().write(to: URL(fileURLWithPath: config.path + ".lock"))
        XCTAssertTrue(BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path)?.contains("writing") == true)
        XCTAssertEqual(try String(contentsOf: config, encoding: .utf8), "{}")
        try FileManager.default.removeItem(atPath: config.path + ".lock")
        _ = BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path)
        try Data("{ \"permissions\":{\"defaultMode\":\"plan\"} }".utf8).write(to: settings)
        let before = try Data(contentsOf: settings)
        try FileManager.default.createDirectory(atPath: settings.path + ".lock", withIntermediateDirectories: false)
        XCTAssertTrue(BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path, automatic: true)?.contains("writing") == true)
        XCTAssertEqual(try Data(contentsOf: settings), before)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.contains(".td-") })
    }

    func testASettingsReadFailureDoesNotReplaceItsContents() throws {
        let root = try folder(), file = root.appendingPathComponent("settings.json")
        try Data("{malformed".utf8).write(to: file)
        XCTAssertTrue(BackendClaudeFirstRun.ensureOnboarded(configDirectory: root.path, home: root.path, automatic: true)?.contains("left alone") == true)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "{malformed")
    }

    func testSymlinkedSettingsAndParentsAreNotFollowed() throws {
        let root = try folder(), target = root.appendingPathComponent("original"), kept = root.appendingPathComponent("kept")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: kept.appendingPathComponent(".claude.json"), withDestinationURL: target)
        XCTAssertTrue(BackendClaudeFirstRun.ensureOnboarded(configDirectory: kept.path, home: root.path)?.contains("left alone") == true)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "{}")
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: kept)
        XCTAssertTrue(BackendClaudeFirstRun.ensureOnboarded(configDirectory: alias.path, home: root.path)?.contains("left alone") == true)
    }

    func testPersonalAbsenceStaysAbsentAndTheSecondPreparationDoesNoWrite() throws {
        let root = try folder(), personal = root.appendingPathComponent("personal"), kept = root.appendingPathComponent("kept")
        XCTAssertNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: nil, home: personal.path, selectedFolder: root.path, automatic: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: personal.path))
        _ = BackendClaudeFirstRun.ensureOnboarded(configDirectory: kept.path, home: root.path, selectedFolder: root.path, automatic: true)
        let files = [kept.appendingPathComponent(".claude.json"), kept.appendingPathComponent("settings.json")]
        let bytes = try files.map { try Data(contentsOf: $0) }
        let dates = try files.map { try FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        XCTAssertNil(BackendClaudeFirstRun.ensureOnboarded(configDirectory: kept.path, home: root.path, selectedFolder: root.path, automatic: true))
        XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, bytes)
        XCTAssertEqual(try files.map { try FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }, dates)
        for file in files { XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600) }
    }

    func testTerminalHelperUsesOnlyThePrivateLaunchEnvironmentAndChatKeepsItsRoute() throws {
        let (_, record, reference) = try account()
        let before = try Data(contentsOf: URL(fileURLWithPath: record.reference))
        let terminal = try BackendClaudeFirstRun.terminalArguments(["--permission-mode", "auto"], environment: reference, automatic: true)
        XCTAssertTrue(terminal.usesHelper)
        XCTAssertEqual(Array(terminal.arguments.prefix(2)), ["--permission-mode", "auto"])
        let object = try settings(terminal.arguments)
        XCTAssertEqual(object["apiKeyHelper"] as? String, "/usr/bin/printenv " + BackendAPIAccountEnvironment.claudeHelperVariable)
        XCTAssertEqual(object["skipAutoPermissionPrompt"] as? Bool, true)
        let unspecified = try BackendClaudeFirstRun.terminalArguments(["--permission-mode", "auto"], environment: reference)
        XCTAssertNil(try settings(unspecified.arguments)["skipAutoPermissionPrompt"], "An inherited/default auto argument is not explicit consent")
        let variables = try XCTUnwrap(object["env"] as? [String: String])
        XCTAssertEqual(variables["ANTHROPIC_API_KEY"], "")
        XCTAssertEqual(variables[BackendAPIAccountEnvironment.subprocessScrub], "")
        XCTAssertNil(variables[BackendAPIAccountEnvironment.claudeHelperVariable])
        var launch = reference
        launch[BackendAPIAccountEnvironment.claudeTerminalHelper] = "1"
        let spawn = BackendSpawnSpec(provider: "claude", command: "/owned/claude", args: terminal.arguments, path: "/usr/bin:/bin",
            env: launch, removeEnv: BackendAPIAccountEnvironment.stripped)
        let resolved = try BackendSessionEnvironment.forSession(id: "fixture", inherited: [:], spawn: spawn)
        XCTAssertEqual(resolved[BackendAPIAccountEnvironment.claudeTerminalHelper], "1", "The real final removal pass must keep the explicit non-secret request")
        let synthetic = "synthetic-private-fixture-value"
        let expanded = try BackendAPIAccountEnvironment.expand(resolved, command: "/owned/claude", readKey: { _ in synthetic })
        XCTAssertEqual(expanded.values[BackendAPIAccountEnvironment.claudeHelperVariable], synthetic)
        XCTAssertNil(expanded.values["ANTHROPIC_API_KEY"])
        XCTAssertNil(expanded.values[BackendAPIAccountEnvironment.claudeTerminalHelper])
        XCTAssertNil(expanded.values[BackendAPIAccountEnvironment.subprocessScrub])
        XCTAssertEqual(expanded.values["CLAUDE_CODE_ENTRYPOINT"], "local-agent")
        let chatSpawn = BackendSpawnSpec(provider: "claude", command: "/owned/claude", args: [], path: "/usr/bin:/bin",
            env: reference, removeEnv: BackendAPIAccountEnvironment.stripped)
        let chatEnvironment = try BackendSessionEnvironment.forSession(id: "chat-fixture",
            inherited: [BackendAPIAccountEnvironment.claudeTerminalHelper: "1"], spawn: chatSpawn)
        let chat = try BackendAPIAccountEnvironment.expand(chatEnvironment, command: "/owned/claude", readKey: { _ in synthetic })
        XCTAssertEqual(chat.values["ANTHROPIC_API_KEY"], synthetic)
        XCTAssertNil(chat.values[BackendAPIAccountEnvironment.claudeHelperVariable])
        XCTAssertFalse(terminal.arguments.joined().contains(synthetic))
        XCTAssertFalse(terminal.arguments.joined().contains(String(synthetic.suffix(12))))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: record.reference)), before)
    }

    func testInheritedHelperValuesCannotTravelToOtherAccountsOrAnOrdinaryLaunch() throws {
        let inherited = [BackendAPIAccountEnvironment.claudeHelperVariable: "synthetic-ambient", BackendAPIAccountEnvironment.claudeTerminalHelper: "1"]
        XCTAssertNil(BackendAPIAccountEnvironment.clean(inherited)[BackendAPIAccountEnvironment.claudeHelperVariable])
        XCTAssertNil(BackendAPIAccountEnvironment.clean(inherited)[BackendAPIAccountEnvironment.claudeTerminalHelper])
        let ordinary = try BackendAPIAccountEnvironment.expand(inherited, command: "/owned/claude")
        XCTAssertNil(ordinary.values[BackendAPIAccountEnvironment.claudeHelperVariable])
        XCTAssertNil(ordinary.values[BackendAPIAccountEnvironment.claudeTerminalHelper])
        for kind in [BackendAPIAccountRecord.Kind.anthropicToken, .openai] {
            let (_, _, reference) = try account(kind)
            let args = ["--permission-mode", "plan"]
            let terminal = try BackendClaudeFirstRun.terminalArguments(args, environment: reference)
            XCTAssertFalse(terminal.usesHelper); XCTAssertEqual(terminal.arguments, args)
        }
        let subscription = try BackendClaudeFirstRun.terminalArguments(["--resume", "fixture"], environment: [:])
        XCTAssertFalse(subscription.usesHelper); XCTAssertEqual(subscription.arguments, ["--resume", "fixture"])
    }

    func testInlineSettingsKeepHooksModesAndEnvironmentInOneArgument() throws {
        let (_, _, reference) = try account()
        let first = #"{"permissions":{"defaultMode":"plan","deny":["Read(private)"]},"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/usr/bin/true"}]}]},"env":{"KEEP":"yes"},"skipAutoPermissionPrompt":false}"#
        let second = #"{"env":{"OTHER":"also"}}"#
        let terminal = try BackendClaudeFirstRun.terminalArguments(["--settings", first, "--permission-mode", "plan", "--settings=" + second], environment: reference)
        XCTAssertEqual(terminal.arguments.filter { $0 == "--settings" }.count, 1)
        let object = try settings(terminal.arguments), permissions = try XCTUnwrap(object["permissions"] as? [String: Any])
        XCTAssertEqual(permissions["defaultMode"] as? String, "plan")
        XCTAssertEqual(permissions["deny"] as? [String], ["Read(private)"])
        XCTAssertNotNil((object["hooks"] as? [String: Any])?["Stop"])
        XCTAssertEqual((object["env"] as? [String: Any])?["KEEP"] as? String, "yes")
        XCTAssertEqual((object["env"] as? [String: Any])?["OTHER"] as? String, "also")
        XCTAssertEqual(object["skipAutoPermissionPrompt"] as? Bool, false)
        XCTAssertEqual(Array(terminal.arguments.prefix(2)), ["--permission-mode", "plan"])
    }

    func testExistingLaunchFileStaysWholeAndIsNeverCopiedIntoTheProcessArguments() throws {
        let (root, record, reference) = try account(), source = root.appendingPathComponent("owned-launch.json")
        let before = #"{ "hooks":{"Stop":[]}, "permissions":{"defaultMode":"default"}, "env":{"KEEP":"yes"}, "large":123456789012345678901, "cost":1.2500 }"#
        try Data(before.utf8).write(to: source)
        let terminal = try BackendClaudeFirstRun.terminalArguments(["--settings", source.path, "--permission-mode", "auto"], environment: reference)
        let index = try XCTUnwrap(terminal.arguments.firstIndex(of: "--settings")), path = terminal.arguments[index + 1]
        XCTAssertTrue(path.hasPrefix(record.home.appendingPathComponent("terminal-launch-settings").path + "/"))
        XCTAssertNotEqual(path, source.path); XCTAssertFalse(terminal.arguments.joined().contains("KEEP"))
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), before)
        let file = URL(fileURLWithPath: path), object = try read(file)
        let derived = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(derived.contains("\"large\":123456789012345678901, \"cost\":1.2500"))
        XCTAssertNotNil(object["apiKeyHelper"]); XCTAssertNotNil((object["hooks"] as? [String: Any])?["Stop"])
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let date = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
        let again = try BackendClaudeFirstRun.terminalArguments(["--settings", source.path, "--permission-mode", "auto"], environment: reference)
        XCTAssertEqual(again.arguments, terminal.arguments)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date, date)
    }

    func testUnreadableLaunchSettingsRefuseBeforeWritingOrReadingCredentials() throws {
        let (root, record, reference) = try account(), source = root.appendingPathComponent("broken.json")
        try Data("{unreadable".utf8).write(to: source)
        for arguments in [["--settings", source.path], ["--settings"], ["--settings", "{unreadable"]] {
            XCTAssertThrowsError(try BackendClaudeFirstRun.terminalArguments(arguments, environment: reference)) { error in
                XCTAssertEqual(error.localizedDescription, "Claude's private launch settings could not be prepared. Its saved settings were left alone.")
            }
        }
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "{unreadable")
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.home.appendingPathComponent("terminal-launch-settings").path))
    }

    func testLauncherWiresTheSelectedFolderExplicitConsentAndTerminalOnlyHelper() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TerminalDeckBackend/BackendSessionLauncher.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(source.contains("if provider.id == \"claude\", input.chat != true {"))
        XCTAssertTrue(source.contains("BackendClaudeFirstRun.terminalArguments(launchArguments, environment: account.environment,"))
        XCTAssertTrue(source.contains("automatic: chosenStart == \"auto\", execSupportsHelper: manager.supportsClaudeTerminalHelper"))
        XCTAssertTrue(source.contains("selectedFolder: input.cwd, automatic: chosenStart == \"auto\""))
        XCTAssertTrue(source.contains("environment[BackendAPIAccountEnvironment.claudeTerminalHelper] = claudeTerminalHelper ? \"1\" : \"0\""))
    }
}
