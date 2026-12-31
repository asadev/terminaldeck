import XCTest
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

final class APIAccountPolicyTests: XCTestCase {
    private func fixture(_ kind: BackendAPIAccountRecord.Kind = .anthropic, endpoint: String? = nil, model: String? = nil,
                         appName: String = "API Account Fixture") throws -> (URL, BackendAccountProfile, BackendAPIAccountRecord) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("api-account-fixture-" + UUID().uuidString)
        let home = root.appendingPathComponent("account-logins/api-home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let profile = BackendAccountProfile(id: "api-key-" + String(repeating: "a", count: 24), name: "check API fixture", provider: kind.provider,
            configDir: home.path, system: false, color: "--accent", createdAt: 0)
        let record = try BackendAPIAccountRecord(profile: profile, appName: appName, kind: kind, baseURL: endpoint, model: model)
        return (root, profile, record)
    }
    func testAPIKeyMetadataDistinguishesAbsenceAccessAndConnectionWithoutReadingAKey() throws {
        let (root, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let matching: [String: Any] = [kSecAttrGeneric as String: record.credentialScope]
        XCTAssertEqual(BackendAPIAccountKeychain.availability(status: errSecSuccess, attributes: matching, record: record), .available)
        XCTAssertEqual(BackendAPIAccountKeychain.availability(status: errSecItemNotFound, attributes: nil, record: record), .missing)
        for code in [errSecInteractionNotAllowed, errSecAuthFailed, errSecNotAvailable] {
            XCTAssertEqual(BackendAPIAccountKeychain.availability(status: code, attributes: nil, record: record), .accessUnavailable)
        }
        XCTAssertEqual(BackendAPIAccountKeychain.availability(status: errSecSuccess, attributes: [:], record: record), .differentEndpoint)
        var changed = record
        changed.baseURL = "https://other.example.test"
        XCTAssertEqual(BackendAPIAccountKeychain.availability(status: errSecSuccess, attributes: matching, record: changed), .differentEndpoint)
        XCTAssertEqual(changed.keychainService, record.keychainService)
        XCTAssertEqual(changed.keychainAccount, record.keychainAccount, "Connection changes keep the same account but require the new endpoint's key")
        let renamed = BackendAccountProfile(id: record.accountID, name: "Renamed display label", provider: record.provider,
            configDir: record.configDirectory, system: false, color: "--accent", createdAt: 0)
        let sameAccount = try BackendAPIAccountRecord(profile: renamed, appName: record.appName, kind: record.kind, baseURL: record.baseURL, model: record.model)
        XCTAssertEqual(sameAccount.keychainService, record.keychainService)
        XCTAssertEqual(sameAccount.keychainAccount, record.keychainAccount, "The display label is never a Keychain lookup name")
        XCTAssertFalse(BackendAPIAccountKeychain.Availability.accessUnavailable.detail.contains("missing"))
        for status in [BackendAPIAccountKeychain.Availability.missing, .accessUnavailable, .differentEndpoint] {
            let diagnostic = CloudSecretsLog.cause(CloudSecretsPlainFailure(status.detail))
            XCTAssertEqual(diagnostic, status.detail)
            XCTAssertTrue(CloudSecretsLog.safe(diagnostic))
        }
    }

    func testSavedAccountContainsOnlyAReferenceAndNonSecretMetadata() throws {
        let (root, profile, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try record.save()
        XCTAssertEqual(try BackendAPIAccountRecord.read(profile), record)
        // One key order for both: a plain encoder writes the same record in another order from one time to the next.
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let encoded = try encoder.encode(record)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("fixture-private-credential"))
        let reference = BackendAPIAccountEnvironment.reference(record)
        XCTAssertEqual(reference[BackendAPIAccountRecord.referenceVariable], record.reference)
        XCTAssertNil(reference["ANTHROPIC_API_KEY"])
        let expanded = try BackendAPIAccountEnvironment.expand(reference, command: "/owned/claude", readKey: { _ in "fixture-private-credential" })
        XCTAssertEqual(expanded.values["ANTHROPIC_API_KEY"], "fixture-private-credential")
        XCTAssertNil(expanded.values[BackendAPIAccountEnvironment.subprocessScrub])
        XCTAssertEqual(expanded.values["CLAUDE_CODE_ENTRYPOINT"], "local-agent")
        XCTAssertNil(record.shellNote)
        XCTAssertNil(expanded.values[BackendAPIAccountRecord.referenceVariable])
        XCTAssertEqual(try encoder.encode(record), encoded)
    }
    func testGeminiStatesItsShellLimitAndGatewayUsesCredentialOnlyScrubbing() throws {
        let (root, _, gemini) = try fixture(.gemini)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(gemini.shellNote, BackendAPIAccountRecord.geminiShellNote)
        let (tokenRoot, _, token) = try fixture(.anthropicToken)
        defer { try? FileManager.default.removeItem(at: tokenRoot) }
        try token.save()
        let expanded = try BackendAPIAccountEnvironment.expand(BackendAPIAccountEnvironment.reference(token), command: "/owned/claude", readKey: { _ in "fixture-key" })
        XCTAssertNil(expanded.values[BackendAPIAccountEnvironment.subprocessScrub])
        XCTAssertEqual(expanded.values["CLAUDE_CODE_ENTRYPOINT"], "local-agent")
        XCTAssertEqual(expanded.values["CLAUDE_CODE_MCP_ALLOWLIST_ENV"], "0")
    }
    func testSelectedAnthropicAccountsDiscardAmbientForcedModeAndKeepChildProtection() throws {
        for kind in [BackendAPIAccountRecord.Kind.anthropic, .anthropicToken] {
            let (root, _, record) = try fixture(kind)
            defer { try? FileManager.default.removeItem(at: root) }
            try record.save()
            var inherited = BackendAPIAccountEnvironment.reference(record)
            inherited[BackendAPIAccountEnvironment.subprocessScrub] = "1"
            inherited["CLAUDE_CODE_ENTRYPOINT"] = "sdk-cli"
            inherited["CLAUDE_CODE_MCP_ALLOWLIST_ENV"] = "1"
            let result = try BackendAPIAccountEnvironment.expand(inherited, command: "/owned/claude", readKey: { _ in "synthetic-credential" })
            XCTAssertNil(result.values[BackendAPIAccountEnvironment.subprocessScrub])
            XCTAssertEqual(result.values["CLAUDE_CODE_ENTRYPOINT"], "local-agent")
            XCTAssertEqual(result.values["CLAUDE_CODE_MCP_ALLOWLIST_ENV"], "0")
            XCTAssertEqual(result.values[kind == .anthropic ? "ANTHROPIC_API_KEY" : "ANTHROPIC_AUTH_TOKEN"], "synthetic-credential")
            XCTAssertNil(BackendAPIAccountEnvironment.clean(inherited)[BackendAPIAccountEnvironment.subprocessScrub])
        }
        let ordinary = try BackendAPIAccountEnvironment.expand([BackendAPIAccountEnvironment.subprocessScrub: "1"], command: "/owned/claude")
        XCTAssertNil(ordinary.values[BackendAPIAccountEnvironment.subprocessScrub])
        XCTAssertNil(ordinary.values["CLAUDE_CODE_ENTRYPOINT"])
    }
    func testOtherLaunchesStripAPIKeysButKeepExistingOAuthVaultBindings() throws {
        let env = ["ANTHROPIC_API_KEY": "dummy-api", "OPENAI_API_KEY": "dummy-openai", "CLAUDE_CODE_OAUTH_TOKEN": "dummy-oauth",
                   "CLAUDE_SECURESTORAGE_CONFIG_DIR": "/owned/vault", "PATH": "/usr/bin"]
        let result = try BackendAPIAccountEnvironment.expand(env, command: "/owned/claude")
        XCTAssertNil(result.values["ANTHROPIC_API_KEY"]); XCTAssertNil(result.values["OPENAI_API_KEY"])
        XCTAssertEqual(result.values["CLAUDE_CODE_OAUTH_TOKEN"], "dummy-oauth")
        XCTAssertEqual(result.values["CLAUDE_SECURESTORAGE_CONFIG_DIR"], "/owned/vault")
        XCTAssertNil(result.secret)
    }
    /// 17 Oct: a session's own Claude Code updater broke the shared global install. No launch may update its CLI.
    func testEveryLaunchEnvironmentTurnsOffTheCLIsOwnUpdater() throws {
        let (root, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try record.save()
        let plain = try BackendAPIAccountEnvironment.expand(["PATH": "/usr/bin", "DISABLE_AUTOUPDATER": "0"], command: "/owned/claude")
        XCTAssertEqual(plain.values["DISABLE_AUTOUPDATER"], "1")
        let account = try BackendAPIAccountEnvironment.expand(BackendAPIAccountEnvironment.reference(record), command: "/owned/claude", readKey: { _ in "fixture-key" })
        XCTAssertEqual(account.values["DISABLE_AUTOUPDATER"], "1")
    }
    func testWrongHomeAndNonProviderCommandCannotReadAKey() throws {
        let (root, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try record.save()
        var env = BackendAPIAccountEnvironment.reference(record)
        env["CLAUDE_CONFIG_DIR"] = "/another/account"
        var reads = 0
        XCTAssertThrowsError(try BackendAPIAccountEnvironment.expand(env, command: "/owned/claude", readKey: { _ in reads += 1; return "fixture-key" }))
        XCTAssertThrowsError(try BackendAPIAccountEnvironment.expand(BackendAPIAccountEnvironment.reference(record), command: "/bin/env", readKey: { _ in reads += 1; return "fixture-key" }))
        XCTAssertEqual(reads, 0)
    }
    func testRoutingOverridesCannotRedirectAnAccountKey() throws {
        let (root, _, record) = try fixture(endpoint: "https://api.example.invalid")
        defer { try? FileManager.default.removeItem(at: root) }
        try record.save()
        var env = BackendAPIAccountEnvironment.reference(record)
        env["ANTHROPIC_BASE_URL"] = "https://wrong.example.invalid"; env["ANTHROPIC_AUTH_TOKEN"] = "other-credential"
        let result = try BackendAPIAccountEnvironment.expand(env, command: "/owned/claude", readKey: { _ in "fixture-key" })
        XCTAssertEqual(result.values["ANTHROPIC_BASE_URL"], record.baseURL)
        XCTAssertNil(result.values["ANTHROPIC_AUTH_TOKEN"])
    }
    func testCredentialScopeChangesWithEndpointButNotWithModel() throws {
        let (root, profile, first) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try BackendAPIAccountRecord(profile: profile, appName: first.appName, kind: .anthropic, baseURL: nil, model: "other-model")
        let endpoint = try BackendAPIAccountRecord(profile: profile, appName: first.appName, kind: .anthropic, baseURL: "https://api.example.invalid", model: nil)
        XCTAssertEqual(first.credentialScope, model.credentialScope)
        XCTAssertNotEqual(first.credentialScope, endpoint.credentialScope)
        let dev = try BackendAPIAccountRecord(profile: profile, appName: "API Fixture Dev", kind: .anthropic, baseURL: nil, model: nil)
        XCTAssertNotEqual(first.keychainService, dev.keychainService)
    }
    func testCodexConfigurationHasKeyringOnlyAndNeverEmbedsTheCredential() throws {
        let (root, _, record) = try fixture(.compatible, endpoint: "https://models.example.invalid/v1", model: "vendor/model")
        defer { try? FileManager.default.removeItem(at: root) }
        try BackendAPIAccountCLI.configure(record)
        let text = try String(contentsOf: record.home.appendingPathComponent("config.toml"), encoding: .utf8)
        XCTAssertTrue(text.contains("cli_auth_credentials_store = \"keyring\""))
        XCTAssertTrue(text.contains("forced_login_method = \"api\""))
        XCTAssertTrue(text.contains("env_key = \"" + BackendAPIAccountRecord.customKeyVariable + "\""))
        XCTAssertTrue(text.contains("model = \"vendor/model\""))
        XCTAssertFalse(text.contains("fixture-private-credential"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.home.appendingPathComponent("auth.json").path))
    }
    // 25 Dec: the account folder is Codex's and Gemini's own settings folder; saving the account keeps what they store there.
    func testSavingTheAccountKeepsCodexsOwnSettings() throws {
        let (root, _, record) = try fixture(.compatible, endpoint: "https://models.example.invalid/v1", model: "vendor/model")
        defer { try? FileManager.default.removeItem(at: root) }
        try BackendAPIAccountCLI.configure(record)
        let file = record.home.appendingPathComponent("config.toml")
        func text() throws -> String { try String(contentsOf: file, encoding: .utf8) }
        let own = "\n# mine\n[mcp_servers.docs]\ncommand = \"docs\"\nargs = [\"--all\"]\n\n[projects.\"/Users/a/site\"]\ntrust_level = \"trusted\"\n"
        let chosen = try text().replacingOccurrences(of: "model = \"vendor/model\"", with: "model = \"vendor/chosen\"\nmodel_reasoning_effort = \"high\"")
        try Data((chosen + own).utf8).write(to: file)
        var changed = record
        changed.baseURL = "https://other.example.invalid/v1"
        try BackendAPIAccountCLI.configure(changed, previous: record)
        XCTAssertTrue(try text().hasSuffix(own))
        XCTAssertTrue(try text().contains("model_reasoning_effort = \"high\""))
        XCTAssertTrue(try text().contains("model = \"vendor/chosen\""))
        XCTAssertTrue(try text().contains("base_url = \"https://other.example.invalid/v1\"")); XCTAssertFalse(try text().contains("models.example.invalid"))
        XCTAssertTrue(try text().contains("exclude = [\"*KEY*\", \"*TOKEN*\", \"*SECRET*\"]"))
        var model = changed
        model.model = "vendor/new"
        try BackendAPIAccountCLI.configure(model, previous: changed)
        XCTAssertTrue(try text().contains("model = \"vendor/new\"")); XCTAssertTrue(try text().hasSuffix(own))
        // Damaged: set aside, never lost, and the account works again.
        try Data("not toml at all".utf8).write(to: file)
        try BackendAPIAccountCLI.configure(model, previous: model)
        XCTAssertTrue(try text().contains("model_provider = \"terminal_deck_api\""))
        let aside = try FileManager.default.contentsOfDirectory(atPath: record.home.path).filter { $0.hasPrefix("config.toml.bak-") }
        XCTAssertEqual(aside.count, 1)
    }
    func testSavingTheAccountKeepsGeminisOwnSettings() throws {
        let (root, _, record) = try fixture(.gemini)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = record.home.appendingPathComponent(".gemini/settings.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"mcpServers":{"docs":{"command":"docs"}},"security":{"auth":{"selectedType":"oauth-personal"},"folderTrust":{"enabled":true}}}"#.utf8).write(to: file)
        try BackendAPIAccountCLI.configure(record, previous: record)
        let saved = try NativeRPCValue.parseJSON(Data(contentsOf: file))
        XCTAssertEqual(saved["mcpServers"]["docs"]["command"].string, "docs")
        XCTAssertEqual(saved["security"]["folderTrust"]["enabled"].bool, true)
        XCTAssertEqual(saved["security"]["auth"]["selectedType"].string, "gemini-api-key")
    }
    func testLocalConnectionNeverReadsOrInjectsAKey() throws {
        let (root, _, record) = try fixture(.compatibleLocal, endpoint: "http://127.0.0.1:12345/v1", model: "local-model")
        defer { try? FileManager.default.removeItem(at: root) }
        try record.save()
        var reads = 0
        let expanded = try BackendAPIAccountEnvironment.expand(BackendAPIAccountEnvironment.reference(record), command: "/owned/codex", readKey: { _ in reads += 1; return "unused" })
        XCTAssertEqual(reads, 0); XCTAssertNil(expanded.secret)
        let request = try BackendAPIAccountCheck.request(record, key: nil)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }
    func testGeminiSettingsAndKeyStayInItsOwnAccountEnvironment() throws {
        let (root, _, record) = try fixture(.gemini)
        defer { try? FileManager.default.removeItem(at: root) }
        try record.save(); try BackendAPIAccountCLI.configure(record)
        var environment = BackendAPIAccountEnvironment.reference(record)
        environment["OPENAI_API_KEY"] = "other-account"; environment["GOOGLE_APPLICATION_CREDENTIALS"] = "/other-account/credential.json"
        let result = try BackendAPIAccountEnvironment.expand(environment, command: "/owned/gemini", readKey: { _ in "fixture-gemini-key" })
        XCTAssertEqual(result.values["GEMINI_API_KEY"], "fixture-gemini-key")
        XCTAssertEqual(result.values["GEMINI_CLI_HOME"], record.configDirectory)
        XCTAssertNil(result.values["OPENAI_API_KEY"])
        XCTAssertNil(result.values["GOOGLE_APPLICATION_CREDENTIALS"])
        let settings = try String(contentsOf: record.home.appendingPathComponent(".gemini/settings.json"), encoding: .utf8)
        XCTAssertTrue(settings.contains("gemini-api-key")); XCTAssertFalse(settings.contains("fixture-gemini-key"))
        let check = try BackendAPIAccountCheck.request(record, key: "fixture-gemini-key")
        XCTAssertEqual(check.url?.path, "/v1beta/models")
        XCTAssertEqual(check.value(forHTTPHeaderField: "x-goog-api-key"), "fixture-gemini-key")
        XCTAssertFalse(check.url!.absoluteString.contains("fixture-gemini-key"))
    }
    func testCompatibleAndGatewayRequestsUseOnlyTheirChosenCredentialRoute() throws {
        for kind in [BackendAPIAccountRecord.Kind.compatible, .anthropicToken] {
            let (root, _, record) = try fixture(kind, endpoint: "https://gateway.example.invalid/v1", model: "vendor/model")
            defer { try? FileManager.default.removeItem(at: root) }
            try record.save()
            let result = try BackendAPIAccountEnvironment.expand(BackendAPIAccountEnvironment.reference(record), command: "/owned/" + kind.provider,
                readKey: { _ in "fixture-gateway-key" })
            XCTAssertEqual(result.values[kind == .compatible ? BackendAPIAccountRecord.customKeyVariable : "ANTHROPIC_AUTH_TOKEN"], "fixture-gateway-key")
            XCTAssertNil(result.values["OPENAI_API_KEY"]); XCTAssertNil(result.values["ANTHROPIC_API_KEY"])
            let check = try BackendAPIAccountCheck.request(record, key: "fixture-gateway-key")
            XCTAssertEqual(check.url?.path, "/v1/models")
            XCTAssertEqual(check.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-gateway-key")
        }
    }
    func testWorkspaceIDAddsTheCheckHeaderOnlyWhenSet() throws {
        let (root, profile, plain) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(try BackendAPIAccountCheck.request(plain, key: "fixture-key").value(forHTTPHeaderField: "anthropic-workspace-id"))
        let scoped = try BackendAPIAccountRecord(profile: profile, appName: plain.appName, kind: .anthropic, baseURL: nil, model: nil, workspaceID: "wrkspc_01ABC")
        XCTAssertEqual(try BackendAPIAccountCheck.request(scoped, key: "fixture-key").value(forHTTPHeaderField: "anthropic-workspace-id"), "wrkspc_01ABC")
        XCTAssertNil(try BackendAPIAccountRecord(profile: profile, appName: plain.appName, kind: .anthropic, baseURL: nil, model: nil, workspaceID: "").workspaceID)
        XCTAssertThrowsError(try BackendAPIAccountRecord(profile: profile, appName: plain.appName, kind: .anthropic, baseURL: nil, model: nil, workspaceID: "abc"))
    }
    func testWorkspaceIDReachesTheSessionOnlyWhenSet() throws {
        let (root, profile, plain) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try plain.save()
        let ambient = BackendAPIAccountEnvironment.reference(plain).merging(["ANTHROPIC_CUSTOM_HEADERS": "x-other: 1"]) { a, _ in a }
        XCTAssertNil(try BackendAPIAccountEnvironment.expand(ambient, command: "/owned/claude", readKey: { _ in "fixture-key" }).values["ANTHROPIC_CUSTOM_HEADERS"])
        let scoped = try BackendAPIAccountRecord(profile: profile, appName: plain.appName, kind: .anthropic, baseURL: nil, model: nil, workspaceID: "wrkspc_01ABC")
        try scoped.save()
        XCTAssertEqual(try BackendAPIAccountRecord.read(profile)?.workspaceID, "wrkspc_01ABC")
        let values = try BackendAPIAccountEnvironment.expand(BackendAPIAccountEnvironment.reference(scoped), command: "/owned/claude", readKey: { _ in "fixture-key" }).values
        XCTAssertEqual(values["ANTHROPIC_CUSTOM_HEADERS"], "anthropic-workspace-id: wrkspc_01ABC")
    }
    func testModelListCheckKeepsCredentialsOutOfURLsAndClassifiesWithoutEchoingErrors() throws {
        let (root, _, record) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try BackendAPIAccountCheck.request(record, key: "fixture-private-credential")
        XCTAssertEqual(request.url?.path, "/v1/models")
        XCTAssertFalse(request.url!.absoluteString.contains("fixture-private-credential"))
        XCTAssertEqual(BackendAPIAccountCheck.classify(status: 401, body: Data()), "invalid")
        XCTAssertEqual(BackendAPIAccountCheck.classify(status: 403, body: Data()), "no-access")
        XCTAssertEqual(BackendAPIAccountCheck.classify(status: 200, body: Data("{\"data\":[]}".utf8)), "valid")
        XCTAssertEqual(BackendAPIAccountCheck.classify(status: 200, body: Data("<html>sign in</html>".utf8)), "no-access")
        // U108 #169: the provider's own reason is kept with the state.
        let workspace = Data(#"{"type":"error","error":{"type":"invalid_request_error","message":"anthropic-workspace-id header is required\nfor this key"}}"#.utf8)
        XCTAssertEqual(BackendAPIAccountCheck.classify(status: 400, body: workspace), "no-access")
        XCTAssertEqual(BackendAPIAccountCheck.detail(status: 400, body: workspace), "anthropic-workspace-id header is required for this key")
        XCTAssertEqual(BackendAPIAccountCheck.detail(status: 400, body: Data(#"{"error":{"code":400,"message":"API key expired. Please renew the API key."}}"#.utf8)), "API key expired. Please renew the API key.")
        XCTAssertEqual(BackendAPIAccountCheck.detail(status: 403, body: Data()), "The provider answered 403.")
        XCTAssertNil(BackendAPIAccountCheck.detail(status: 200, body: Data("{\"data\":[]}".utf8)))
    }
    func testFragmentedOutputRedactsBeforeAnyConsumerReceivesIt() {
        let secret = "fixture-private-credential"
        let filter = BackendAPISecretStream(secret)
        var result = Data()
        for byte in ("before " + secret + " after").utf8 { result.append(filter.feed(Data([byte]))) }
        result.append(filter.finish())
        XCTAssertEqual(String(decoding: result, as: UTF8.self), "before [redacted] after")
        XCTAssertFalse(String(decoding: result, as: UTF8.self).contains(secret))
    }

    // 18 Oct (#219): an API account that could not be made leaves no empty folder behind.
    func testFailedAddLeavesNoAccountFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("api-account-add-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = try BackendAccountConfiguration(dataDirectory: root.appendingPathComponent("data"), homeDirectory: root.appendingPathComponent("home"),
            appName: "API Account Fixture", appID: "terminaldeck", helperExecutable: URL(fileURLWithPath: "/usr/bin/true"), inheritedEnvironment: [:])
        let service = BackendAPIAccountService(configuration: configuration, access: .init(
            find: { _, _ in nil }, list: { _ in [] },
            create: { _, _, _, _ in throw BackendAccountFailure("Fixture: the account store refused.") },
            rename: { _, _, _ in throw BackendAccountFailure("unused") }, remove: { _, _ in .null }), authorizeMutation: { _ in })
        do {
            _ = try await service.invoke("profiles:api:add", args: [.object([.init("name", .string("Work")), .init("kind", .string("openai"))])],
                                         context: NativeRPCContext(caller: .nativeApp, ownerID: "api-account-test"))
            XCTFail("The refused account must not be added.")
        } catch {}
        let left = (try? FileManager.default.contentsOfDirectory(atPath: configuration.accountLoginsRoot.path)) ?? []
        XCTAssertTrue(left.filter { $0.hasPrefix("api-") }.isEmpty, "left behind: \(left)")
    }
    // 25 Dec: a broken Codex earlier on the PATH is not used for the login when the session runs another copy.
    func testTheAPILoginUsesTheCodexTheSessionRuns() async throws {
        let (root, _, record) = try fixture(.openai)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("old/codex"), good = root.appendingPathComponent("good/codex")
        for file in [old, good] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: file)
            XCTAssertEqual(chmod(file.path, 0o700), 0)
        }
        // Already logged in with the good copy: using that one needs no second login, using the old one would fail.
        try BackendAccountFiles.writeAtomic(JSONEncoder().encode(BackendAPIAccountCLI.Receipt(executable: good.path, revision: record.credentialRevision)),
            to: record.home.appendingPathComponent(BackendAPIAccountCLI.receiptName))
        try await BackendAPIAccountCLI.prepare(record, executable: good.path, path: old.deletingLastPathComponent().path, inherited: [:])
    }
    // 25 Dec: the Codex an account logged in with is gone. Another one logs it out; with none, a note, never a refusal.
    func testRemovingALoginWhoseCodexIsGoneNeverStops() async throws {
        let (root, _, record) = try fixture(.openai)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = record.home.appendingPathComponent(BackendAPIAccountCLI.receiptName)
        let gone = try JSONEncoder().encode(BackendAPIAccountCLI.Receipt(executable: root.appendingPathComponent("old/codex").path))
        try BackendAccountFiles.writeAtomic(gone, to: file)
        let none = try await BackendAPIAccountCLI.removeLogin(record, inherited: [:], path: root.appendingPathComponent("empty").path)
        XCTAssertEqual(none, BackendAPIAccountCLI.loginKept)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let bin = root.appendingPathComponent("bin"), codex = bin.appendingPathComponent("codex")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho \"$1\" > \"$CODEX_HOME/ran\"\n".utf8).write(to: codex)
        XCTAssertEqual(chmod(codex.path, 0o700), 0)
        try BackendAccountFiles.writeAtomic(gone, to: file)
        let other = try await BackendAPIAccountCLI.removeLogin(record, inherited: [:], path: bin.path)
        XCTAssertNil(other)
        XCTAssertEqual(try String(contentsOf: record.home.appendingPathComponent("ran"), encoding: .utf8), "logout\n")
        // The noted Codex is still there but does not start any more: the other one does it, and alone it is a note.
        let broken = root.appendingPathComponent("broken/codex")
        try FileManager.default.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 127\n".utf8).write(to: broken)
        XCTAssertEqual(chmod(broken.path, 0o700), 0)
        let noted = try JSONEncoder().encode(BackendAPIAccountCLI.Receipt(executable: broken.path))
        try BackendAccountFiles.writeAtomic(noted, to: file)
        let second = try await BackendAPIAccountCLI.removeLogin(record, inherited: [:], path: bin.path)
        XCTAssertNil(second)
        try BackendAccountFiles.writeAtomic(noted, to: file)
        let failed = try await BackendAPIAccountCLI.removeLogin(record, inherited: [:], path: root.appendingPathComponent("empty").path)
        XCTAssertEqual(failed, BackendAPIAccountCLI.loginNotCleared)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
    // 25 Dec: the last step of Add fails: the row and the folder go again, and a broken account hides no other one.
    func testAddThatFailsAtItsLastStepTakesTheRowAway() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("api-account-undo-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = try BackendAccountConfiguration(dataDirectory: root.appendingPathComponent("data"), homeDirectory: root.appendingPathComponent("home"),
            appName: "API Account Fixture", appID: "terminaldeck", helperExecutable: URL(fileURLWithPath: "/usr/bin/true"), inheritedEnvironment: [:])
        final class Rows: @unchecked Sendable {
            let lock = NSLock(); var removed: [String] = []
            func remove(_ id: String) { lock.withLock { removed.append(id) } }
            var all: [String] { lock.withLock { removed } }
        }
        let rows = Rows(), id = "api-key-" + String(repeating: "b", count: 24)
        let service = BackendAPIAccountService(configuration: configuration, access: .init(
            find: { _, _ in nil }, list: { _ in [] },
            create: { _, provider, folder, _ in
                // A folder where the settings file belongs: writing it must fail.
                try FileManager.default.createDirectory(atPath: folder + "/" + BackendAPIAccountRecord.fileName + "/x", withIntermediateDirectories: true)
                return .init(id: id, name: "pending", provider: provider, configDir: folder, system: false, color: "--accent", createdAt: 0)
            },
            rename: { id, name, _ in
                let folder = try FileManager.default.contentsOfDirectory(atPath: configuration.accountLoginsRoot.path).first { $0.hasPrefix("api-") } ?? ""
                return .init(id: id, name: name, provider: "codex", configDir: configuration.accountLoginsRoot.appendingPathComponent(folder).path,
                             system: false, color: "--accent", createdAt: 0)
            },
            remove: { id, _ in rows.remove(id); return .object([.init("removed", .bool(true))]) }), authorizeMutation: { _ in })
        do {
            _ = try await service.invoke("profiles:api:add", args: [.object([.init("name", .string("Work")), .init("kind", .string("openai"))])],
                                         context: NativeRPCContext(caller: .nativeApp, ownerID: "api-account-test"))
            XCTFail("An account without its settings must not be added.")
        } catch {}
        XCTAssertEqual(rows.all, [id])
        let left = (try? FileManager.default.contentsOfDirectory(atPath: configuration.accountLoginsRoot.path)) ?? []
        XCTAssertTrue(left.filter { $0.hasPrefix("api-") }.isEmpty, "left behind: \(left)")
    }
    // 25 Dec: a refused change says why: a field that is not part of it, a session that uses it, or an account that is gone.
    func testARefusedConnectionChangeNamesItsOwnReason() async throws {
        let (root, profile, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = try BackendAccountConfiguration(dataDirectory: root, homeDirectory: root.appendingPathComponent("home"),
            appName: "API Account Fixture", appID: "terminaldeck", helperExecutable: URL(fileURLWithPath: "/usr/bin/true"), inheritedEnvironment: [:])
        let mine = BackendAccountProfile(id: profile.id, name: profile.name, provider: profile.provider,
            configDir: configuration.accountLoginsRoot.appendingPathComponent("api-home").path, system: false, color: "--accent", createdAt: 0)
        try FileManager.default.createDirectory(atPath: mine.configDir, withIntermediateDirectories: true)
        try BackendAPIAccountRecord(profile: mine, appName: "API Account Fixture", kind: .anthropic, baseURL: nil, model: nil).save()
        func refusal(_ field: String, _ value: String, busy: Bool) async throws -> String {
            let service = BackendAPIAccountService(configuration: configuration, access: .init(
                find: { _, _ in mine }, list: { _ in [mine] }, create: { _, _, _, _ in throw BackendAccountFailure("unused") },
                rename: { _, _, _ in throw BackendAccountFailure("unused") }, remove: { _, _ in .null }), authorizeMutation: { _ in },
                inUse: { _ in BackendAccountUse(sessions: busy ? ["Work"] : []) })
            do {
                _ = try await service.invoke("profiles:api:update", args: [.object([.init("id", .string(mine.id)), .init(field, .string(value))])],
                                             context: NativeRPCContext(caller: .nativeApp, ownerID: "api-account-test"))
                return ""
            } catch { return error.localizedDescription }
        }
        let name = try await refusal("name", "New", busy: false), extra = try await refusal("colour", "red", busy: false)
        let busy = try await refusal("model", "other", busy: true), fine = try await refusal("model", "other", busy: false)
        XCTAssertTrue(name.contains("Settings"), name); XCTAssertFalse(name.contains("sessions"), name)
        XCTAssertFalse(extra.isEmpty); XCTAssertFalse(extra.contains("sessions"), extra)
        XCTAssertTrue(busy.contains("sessions"), busy)
        XCTAssertEqual(fine, "")
    }
    // 18 Oct (#521): a Codex API account logs Codex in once per key, not at every start.
    func testCodexAPILoginRunsOncePerKeyRevision() async throws {
        let (root, _, record) = try fixture(.openai)
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin"), codex = bin.appendingPathComponent("codex")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        // A login here would fail: a launch that skips it succeeds.
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: codex)
        XCTAssertEqual(chmod(codex.path, 0o700), 0)
        try BackendAccountFiles.writeAtomic(JSONEncoder().encode(BackendAPIAccountCLI.Receipt(executable: codex.path, revision: record.credentialRevision)),
            to: record.home.appendingPathComponent(BackendAPIAccountCLI.receiptName))
        try await BackendAPIAccountCLI.prepare(record, path: bin.path, inherited: [:])
        var changed = record
        changed.credentialRevision += 1
        do { try await BackendAPIAccountCLI.prepare(changed, path: bin.path, inherited: [:]); XCTFail("A new key must log Codex in again.") } catch {}
    }
}
