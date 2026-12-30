import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("A Claude session follows its chip")
struct LoginFollowChipTests {
    private func remembered(_ email: String, folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let value = NativeRPCValue.object([.init("oauthAccount", .object([.init("emailAddress", .string(email))]))])
        try value.encodedJSON().write(to: folder.appendingPathComponent(".claude.json"))
    }
    private func launch(_ runtime: BackendF4Runtime) async throws -> BackendAccountLaunch {
        try await runtime.adapter.resolve(BackendCreateSessionInput(cwd: runtime.root.path, cols: 80, rows: 24, provider: "claude"),
            provider: BackendProviderSpec(id: "claude", command: "/bin/true", args: [], resumeArgs: []),
            loginPath: "/usr/bin:/bin", context: BackendLaunchContext(isAppComposed: true, fromWindow: true))
    }
    @Test func signedOutDefaultStartsOnMatchingSavedLoginAndNamesIt() async throws {
        let runtime = try await BackendF4Runtime.wire()
        do {
            let saved = try await runtime.create("Work")
            try remembered("work@example.com", folder: URL(fileURLWithPath: saved.configDir))
            try FileManager.default.createDirectory(atPath: runtime.configuration.systemDirectory("claude"), withIntermediateDirectories: true)
            try remembered("work@example.com", folder: runtime.configuration.homeDirectory)
            _ = await runtime.put(saved.id, #"{"claudeAiOauth":{"accessToken":"fixture-access","refreshToken":"fixture-refresh","expiresAt":4102444800000,"subscriptionType":"max"}}"#)
            await runtime.adapter.setSignInCheck { profile, _ in profile.system ? "signed-out" : "signed-in" }
            let account = try await launch(runtime)
            #expect(account.profile?.id == saved.id)
            #expect(account.environment["CLAUDE_CONFIG_DIR"] == saved.configDir)
            let served = await runtime.find(account.environment[runtime.ticketKey] ?? "", configDir: saved.configDir)
            var servedCode: Int32?
            if case .exit(let reply) = served { servedCode = reply.code }
            #expect(servedCode == 0, "the selected saved login is served to this launch")
            let chip = AccountChipRules.chipIdentity(knownEmail: "work@example.com", current: (saved.id, saved.name, false),
                live: CodingAISignIn(state: .signedIn, account: "work@example.com"))
            #expect(chip.label == "work@example.com" && chip.verified)
            await runtime.adapter.abandon(account)
            _ = await runtime.dispose(removeRoot: true)
        } catch { _ = await runtime.dispose(removeRoot: true); throw error }
    }
    @Test func noMatchingLoginRefusesWithSignInAndNeverUsesAnotherEmail() async throws {
        let runtime = try await BackendF4Runtime.wire()
        do {
            let saved = try await runtime.create("other@example.com")
            try remembered("work@example.com", folder: runtime.configuration.homeDirectory)
            await runtime.adapter.setSignInCheck { profile, _ in profile.system ? "signed-out" : "signed-in" }
            do { _ = try await launch(runtime); Issue.record("A different email must never be chosen") }
            catch { #expect(error.localizedDescription.contains(BackendAccountLaunchAdapter.notSignedInMarker)); #expect(error.localizedDescription.contains("Sign in")) }
            #expect(saved.name == "other@example.com")
            _ = await runtime.dispose(removeRoot: true)
        } catch { _ = await runtime.dispose(removeRoot: true); throw error }
    }
    /// 25 Dec: the project's own .claude settings name the way in, so a signed-out Mac login does not stop the session.
    @Test func aProjectsOwnKeyHelperStartsTheSessionOnTheSignedOutMacLogin() async throws {
        for name in ["settings.json", "settings.local.json"] {
            let runtime = try await BackendF4Runtime.wire()
            do {
                await runtime.adapter.setSignInCheck { profile, _ in profile.system ? "signed-out" : "signed-in" }
                let folder = runtime.root.appendingPathComponent(".claude")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(#"{"apiKeyHelper":"/usr/local/bin/key"}"#.utf8).write(to: folder.appendingPathComponent(name))
                let account = try await launch(runtime)
                #expect(account.profile?.id == "system")
                await runtime.adapter.abandon(account)
                _ = await runtime.dispose(removeRoot: true)
            } catch { _ = await runtime.dispose(removeRoot: true); throw error }
        }
    }
    @Test func staleSavedEmailCannotPickADifferentSignedInEmail() async throws {
        let runtime = try await BackendF4Runtime.wire()
        do {
            let saved = try await runtime.create("Work")
            try remembered("work@example.com", folder: URL(fileURLWithPath: saved.configDir))
            try remembered("work@example.com", folder: runtime.configuration.homeDirectory)
            await runtime.adapter.setSignInCheck(identity: { _ in "other@example.com" }) { profile, _ in
                profile.system ? "signed-out" : "signed-in"
            }
            do { _ = try await launch(runtime); Issue.record("A stale saved email must not pick a different actual login") }
            catch { #expect(error.localizedDescription.contains(BackendAccountLaunchAdapter.notSignedInMarker)) }
            _ = await runtime.dispose(removeRoot: true)
        } catch { _ = await runtime.dispose(removeRoot: true); throw error }
    }
    @Test func signedInDefaultStaysDefault() async throws {
        let runtime = try await BackendF4Runtime.wire()
        do {
            _ = try await runtime.create("work@example.com")
            await runtime.adapter.setSignInCheck { _, _ in "signed-in" }
            let account = try await launch(runtime)
            #expect(account.profile?.id == "system")
            await runtime.adapter.abandon(account)
            _ = await runtime.dispose(removeRoot: true)
        } catch { _ = await runtime.dispose(removeRoot: true); throw error }
    }
    @Test func duplicateMatchingLoginsAskUnlessAnExistingChoiceNamesOne() throws {
        let first = LoginAgainTests.kept
        var second = first; second.id = "kept-2"
        let matches = BackendDefaultClaudeLogin.candidates(remembered: "work@example.com", signedIn: [first, second],
            emails: [first.id: "work@example.com", second.id: "work@example.com"])
        #expect(matches.count == 2)
        do { _ = try BackendDefaultClaudeLogin.choose(matches, preferred: []); Issue.record("Switch must ask") }
        catch { #expect(error.localizedDescription == BackendDefaultClaudeLogin.chooseMarker) }
        #expect(try BackendDefaultClaudeLogin.choose(matches, preferred: [second.id])?.id == second.id)
    }
    @Test func actualLaunchAsksForDuplicateMatchingSavedLogins() async throws {
        let runtime = try await BackendF4Runtime.wire()
        do {
            for name in ["Work", "Personal"] {
                let saved = try await runtime.create(name)
                try remembered("work@example.com", folder: URL(fileURLWithPath: saved.configDir))
            }
            try remembered("work@example.com", folder: runtime.configuration.homeDirectory)
            await runtime.adapter.setSignInCheck { profile, _ in profile.system ? "signed-out" : "signed-in" }
            do { _ = try await launch(runtime); Issue.record("Switch must ask before a process starts") }
            catch { #expect(error.localizedDescription == BackendDefaultClaudeLogin.chooseMarker) }
            let profiles = await runtime.profiles
            let saved = try #require(try await profiles.list(provider: "claude").first { !$0.system })
            try await profiles.markUsed(id: saved.id, projectPath: runtime.root.path)
            let picked = try await launch(runtime)
            #expect(picked.profile?.id == saved.id, "the project's last-used account breaks the tie")
            await runtime.adapter.abandon(picked)
            _ = await runtime.dispose(removeRoot: true)
        } catch { _ = await runtime.dispose(removeRoot: true); throw error }
    }
    @Test func startupReadiesHootWithTwoMatchingSavedLoginsAndNoPreferredID() async throws {
        let runtime = try await BackendF4Runtime.wire()
        do {
            let second = try await runtime.create("Second")
            let first = try await runtime.create("First")
            try remembered("work@example.com", folder: runtime.configuration.homeDirectory)
            for profile in [second, first] {
                try remembered("work@example.com", folder: URL(fileURLWithPath: profile.configDir))
            }
            await runtime.adapter.setSignInCheck { profile, _ in profile.system ? "signed-out" : "signed-in" }
            let profiles = await runtime.profiles
            let ready = BackendHootReadyDefaults(settings: BackendAppSettingsStore(userData: runtime.root), enabled: true,
                profiles: { provider, folder in
                    let selected = try await profiles.resolve(sessionProfileID: nil, projectPath: folder, provider: provider.rawValue)
                    return [selected]
                }, available: { $0 == .claude }, signedIn: { profile, _ in !profile.system })
            let initial = try await ready.read(projectPath: runtime.root.path)
            #expect(initial.ready && initial.profile?.id == first.id)

            try await profiles.markUsed(id: first.id, projectPath: "/another/first-project")
            try await profiles.markUsed(id: second.id, projectPath: "/another/second-project")
            let recent = try await ready.read(projectPath: runtime.root.path)
            #expect(recent.ready && recent.profile?.id == second.id)

            try await profiles.setDefault(first.id)
            let app = try await profiles.resolve(sessionProfileID: "system", projectPath: nil, provider: "claude")
            #expect(app.id == first.id, "a matching app preference outranks use in another project")
            #expect(try await profiles.snapshot().levels.app["claude"] == first.id)
            _ = await runtime.dispose(removeRoot: true)
        } catch { _ = await runtime.dispose(removeRoot: true); throw error }
    }
    #if TD_HOST_ACCOUNT_BRIDGE
    @Test func retainedHostChoiceErrorRetriesUnattendedReadWithAMatchingID() async throws {
        let root = try BackendF4Runtime.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let configuration = try BackendF4Runtime.configuration(root)
        try remembered("work@example.com", folder: configuration.homeDirectory)
        var local = LoginAgainTests.system
        local.configDir = configuration.systemDirectory("claude")
        let system = local
        let first = LoginAgainTests.kept
        var duplicate = first
        duplicate.id = first.id + "-2"
        var other = first
        other.id = "a-different-account"
        let listed = [system, duplicate, other, first], otherID = other.id
        let snapshot = BackendHOSTAccountControlProfiles(.init(profiles: Array(listed.dropFirst()), defaultProfileID: nil,
            projectDefaults: [:], systemNames: [:]))
        let paths = try BackendHOSTPaths(dataDirectory: configuration.dataDirectory)
        _ = try paths.secret(create: true)
        let server = try BackendHOSTServer(paths: paths, hostVersion: "fixture", manager: BackendPTYManager(inheritedEnvironment: [:], onEvent: { _ in }),
            launch: { _ in throw BackendHOSTFailure.unavailable }, snapshot: { _ in nil }, onIdle: {}, resource: { method, payload in
                #expect(method == "account.facade")
                let request = try JSONDecoder().decode(BackendHOSTAccountControlRequest.self, from: payload)
                let args = try request.arguments()
                #expect(!request.mutation)
                switch request.channel {
                case "host.profiles.resolve":
                    guard let picked = args.first?["sessionProfileId"].string,
                          let profile = listed.first(where: { $0.id == picked && !$0.system }) else {
                        throw BackendAccountFailure(BackendDefaultClaudeLogin.chooseMarker)
                    }
                    return try JSONEncoder().encode(profile)
                case "host.profiles.list": return try JSONEncoder().encode(listed)
                case "host.profiles.snapshot": return try JSONEncoder().encode(snapshot)
                case "profiles:signin":
                    let email = args.first?.string == otherID ? "other@example.com" : "work@example.com"
                    return try NativeRPCValue.object([.init("state", .string("signed-in")), .init("account", .string(email))]).encodedJSON()
                default: throw BackendHOSTFailure.invalid("Unexpected fixture request.")
                }
            })
        defer { server.stopListening() }
        let client = try BackendHOSTClient(paths: paths)
        defer { client.detach() }
        let context = BackendF4Runtime.context, attachment = UUID()
        let authority = BackendHOSTAccountControlAuthority(hostInstance: client.hello.instance, currentAttachment: { attachment },
            authorizeRPC: { actual, _, _ in #expect(actual.ownerID == context.ownerID) },
            authorizeMetadata: { _ in }, authorizeMutation: { _ in Issue.record("Startup must remain read-only") })
        let frontend = BackendHOSTAccountControlFrontend(client: client, authority: authority, configuration: configuration)
        let startup = try await frontend.resolve(sessionProfileID: nil, projectPath: root.path, provider: "claude", context: context)
        #expect(startup.id == first.id)
        do {
            _ = try await BackendDefaultClaudeLogin.$asksForChoice.withValue(true) {
                try await frontend.resolve(sessionProfileID: nil, projectPath: root.path, provider: "claude", context: context)
            }
            Issue.record("The older host’s Switch choice must still reach the new session")
        } catch { #expect(error.localizedDescription.contains(BackendDefaultClaudeLogin.chooseMarker)) }
    }
    #endif

    @Test func onlySavedLoginIsUsedOnlyWhenDefaultRemembersNoEmail() throws {
        let saved = LoginAgainTests.kept
        #expect(BackendDefaultClaudeLogin.candidates(remembered: nil, signedIn: [saved], emails: [:]) == [saved])
        #expect(BackendDefaultClaudeLogin.candidates(remembered: "someone@example.com", signedIn: [saved], emails: [saved.id: "work@example.com"]).isEmpty)
    }
    @Test func freshSignInAndOtherCredentialsKeepDefault() async throws {
        let root = try BackendF4Runtime.makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = try BackendF4Runtime.configuration(root)
        var configured = LoginAgainTests.system; configured.configDir = config.systemDirectory("claude")
        let system = configured
        let unchanged = try await BackendDefaultClaudeLogin.resolve(system, saved: [LoginAgainTests.kept], preferred: [], configuration: config,
            check: { _, fresh in fresh ? "signed-in" : "signed-out" })
        #expect(unchanged.id == "system")
        let withKey = try await BackendDefaultClaudeLogin.$environmentOverrides.withValue(["ANTHROPIC_API_KEY": "fixture"]) {
            try await BackendDefaultClaudeLogin.resolve(system, saved: [LoginAgainTests.kept], preferred: [], configuration: config, check: { _, _ in "signed-out" })
        }
        #expect(withKey.id == "system")
    }
    @Test func uncheckedDefaultNeverShowsItsRememberedEmail() {
        #expect(AccountChipRules.chipIdentity(knownEmail: "old@example.com", current: ("work", "Work", false),
            live: CodingAISignIn(state: .signedIn, account: "current@example.com")).label == "current@example.com")
        #expect(AccountChipRules.chipIdentity(knownEmail: "work@example.com", current: ("system", "Default", true), live: nil).label == "Checking…")
    }
}
