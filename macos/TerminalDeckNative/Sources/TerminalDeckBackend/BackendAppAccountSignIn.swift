import Foundation
import TerminalDeckNativeCore

public struct BackendAppAccountAuthAnswer: Sendable, Equatable {
    public let loggedIn: Bool
    public let account: String?
    public let plan: String?
}
public struct BackendAppAccountSignInReport: Sendable, Equatable {
    public let profileId: String
    public let provider: String
    public let state: String
    public let account: String?
    public let plan: String?
    public let detail: String
    public let command: String
    public let checkedAt: Double
    /// 4 Nov: a signed-out login's last address, as the AI itself still remembers it ("Last signed in here as …").
    public var remembered: String? = nil
    public var wireValue: NativeRPCValue {
        let value = NativeRPCValue.object([.init("profileId", .string(profileId)), .init("provider", .string(provider)), .init("state", .string(state)),
            .init("account", account.map(NativeRPCValue.string) ?? .null), .init("plan", plan.map(NativeRPCValue.string) ?? .null),
            .init("detail", .string(detail)), .init("command", .string(command)), .init("checkedAt", .number(checkedAt))])
        return remembered.map { value.setting("remembered", .string($0)) } ?? value
    }
}
public struct BackendAppAccountGeminiSignIn: Sendable, Equatable {
    public let signedIn: Bool
    public let account: String?
    public let method: String?
    public let evidence: String?
    public var description: String {
        if !signedIn { return "Not signed in. Press Sign in and Gemini opens in a session, where it asks which Google account to use." }
        if let account, let method { return "Signed in as \(account) · \(method)" }
        if let account { return "Signed in as \(account)" }
        if let method { return "Signed in with \(method)" }
        return "Signed in."
    }
}
public enum BackendAppAccountSignInParsing {
    public static let timeoutMilliseconds = 10_000
    public static let cacheMilliseconds = 30_000
    static func text(_ value: NativeRPCValue) -> String? {
        value.string.flatMap { value in let clean = value.trimmingCharacters(in: .whitespacesAndNewlines); return clean.isEmpty ? nil : clean }
    }
    public static func accountEnvironment(_ profile: BackendAccountProfile, provider: String, inherited: [String: String], path: String,
                                          vaultVariables: Set<String>, overrides: [String: String] = [:], shimDirectory: String? = nil) -> [String: String] {
        // An outer Claude Code's own markers (CLAUDE_CODE_*, CLAUDECODE …) never reach a probe:
        // with them a status check runs as that session's child or signs in as its account
        // (walk 4: a leaked launcher env wrote the wrong account into a fresh config).
        var env = BackendSessionEnvironment.stripInherited(inherited)
        for key in vaultVariables { env[key] = nil }
        env["PATH"] = path
        // sessionEnv: the machine's own install exports nothing; an account
        // exports its agent's own variable only (accountEnv).
        if !profile.system { env.merge(BackendAccountStrategies.accountEnv(provider: provider, account: (profile.provider, profile.configDir))) { _, new in new } }
        env.merge(overrides) { _, new in new }
        if let shimDirectory { env["PATH"] = ([shimDirectory] + path.split(separator: ":").map(String.init).filter { $0 != shimDirectory }).joined(separator: ":") }
        return env
    }
    public static func unsupportedReason(_ provider: String) -> String {
        BackendAccountStrategies.unsupportedReason(provider)
    }
    public static func claude(_ raw: String) -> BackendAppAccountAuthAnswer? {
        guard let first = raw.firstIndex(of: "{"), let last = raw.lastIndex(of: "}"), last > first,
              let value = try? NativeRPCValue.parseJSON(Data(raw[first...last].utf8)), value.fields != nil,
              let loggedIn = value["loggedIn"].bool else { return nil }
        return .init(loggedIn: loggedIn, account: text(value["email"]) ?? text(value["orgName"]), plan: text(value["subscriptionType"]) ?? text(value["authMethod"]))
    }
    public static func codex(_ raw: String) -> BackendAppAccountAuthAnswer? {
        for line in raw.components(separatedBy: "\n") {
            let line = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("Not logged in") { return .init(loggedIn: false, account: nil, plan: nil) }
            if line.hasPrefix("Logged in using") {
                let plan = String(line.dropFirst("Logged in using".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                let email = raw.range(of: #"[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, options: .regularExpression).map { String(raw[$0]) }
                return .init(loggedIn: true, account: email, plan: plan.hasPrefix("ChatGPT") ? "ChatGPT" : (plan.isEmpty ? nil : plan))
            }
        }
        return nil
    }
    public static func describe(_ answer: BackendAppAccountAuthAnswer, signInCommand: String? = nil) -> String {
        if !answer.loggedIn {
            return signInCommand.map { "Not signed in. Open a session with this account to log in, or run `\($0)`." }
                ?? "Not signed in. Open a session with this account to log in."
        }
        if let account = answer.account, let plan = answer.plan { return "Signed in as \(account) · \(plan)" }
        if let account = answer.account { return "Signed in as \(account)" }
        if let plan = answer.plan { return "Signed in using \(plan)" }
        return "Signed in."
    }
    public static func report(profileID: String, provider: String, command: String, probe: BackendAppSessionCommandResult,
                              now: Double = Date().timeIntervalSince1970 * 1000) -> BackendAppAccountSignInReport {
        let raw = probe.stdout + "\n" + probe.stderr
        let answer = BackendAccountStrategies.strategy(provider)?.statusFormat == .codexText ? codex(raw) : claude(raw)
        let state: String, detail: String
        if let answer {
            return .init(profileId: profileID, provider: provider, state: answer.loggedIn ? "signed-in" : "signed-out", account: answer.account, plan: answer.plan,
                detail: describe(answer, signInCommand: BackendAccountStrategies.signInCommandLine(provider, bin: BackendAccountStrategies.bin(provider))), command: command, checkedAt: now)
        } else if probe.killed {
            state = "unknown"; detail = "The agent did not answer within 10 seconds, so this account's sign-in state is unread."
        } else {
            state = "unknown"
            let said = (probe.stderr + "\n" + probe.stdout).components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            detail = said.map { "Could not read this account's sign-in state. \(command) said: \(String(decoding: Array($0.utf16.prefix(160)), as: UTF16.self))" }
                ?? "Could not read this account's sign-in state — \(command) answered nothing."
        }
        return .init(profileId: profileID, provider: provider, state: state, account: nil, plan: nil, detail: detail, command: command, checkedAt: now)
    }
    public static func geminiDirectory(environment: [String: String], home: String) -> String {
        let configured = environment["GEMINI_CLI_HOME"] ?? ""
        return URL(fileURLWithPath: configured.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? home : configured).appendingPathComponent(".gemini").path
    }
    public static func gemini(environment: [String: String], accounts: NativeRPCValue, settings: NativeRPCValue,
                              credentialsFilePresent: Bool, keychainPresent: Bool) -> BackendAppAccountGeminiSignIn {
        let apiKey = ["GEMINI_API_KEY", "GOOGLE_API_KEY"].first { !(environment[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let account = text(accounts["active"]), selected = text(settings["security"]["auth"]["selectedType"])
        let labels = ["oauth-personal": "Google account", "gemini-api-key": "Gemini API key", "vertex-ai": "Vertex AI", "cloud-shell": "Cloud Shell"]
        let method = apiKey.map { "an API key in \($0)" } ?? selected.map { labels[$0] ?? $0 } ?? (keychainPresent || credentialsFilePresent ? "Google account" : nil)
        let evidence = keychainPresent ? "keychain" : credentialsFilePresent ? "oauth_creds.json" : apiKey ?? (account != nil ? "google_accounts.json" : selected != nil ? "settings.json" : nil)
        return .init(signedIn: keychainPresent || credentialsFilePresent || apiKey != nil || account != nil, account: account, method: method, evidence: evidence)
    }
}

/// Small read/probe seam: production delegates to the existing single account
/// owners; tests supply metadata and fake process evidence without a vault.
public protocol BackendAppAccountSignInDependencies: Sendable {
    var configuration: BackendAccountConfiguration { get }
    func find(_ id: String) async throws -> BackendAccountProfile?
    func managed(_ profile: BackendAccountProfile) async -> Bool
    func summaries() async throws -> [BackendAccountVaultSummary]
    /// TS runtime.ts `usable()`: this process can answer the agent's logins (the vault opens).
    func vaultUsable() async -> Bool
    func loginPath() async throws -> String
    func binary(_ provider: String, path: String, refresh: Bool) async -> BackendNativeProviders.Binary
    func probeEnvironment(_ profile: BackendAccountProfile, provider: String, path: String) async throws -> [String: String]
    func recheck(_ profile: BackendAccountProfile) async throws
    func readJSON(_ file: URL) -> NativeRPCValue
    func nonEmptyFile(_ file: URL) -> Bool
}
extension BackendAppAccountSignInDependencies {
    /// Conformers that predate the vault rule answer from `summaries()`.
    public func vaultUsable() async -> Bool { (try? await summaries()) != nil }
}
public struct BackendAppAccountSignInNativeDependencies: BackendAppAccountSignInDependencies {
    private let accounts: BackendAccountLaunchAdapter
    private let providers: BackendNativeProviders
    public let configuration: BackendAccountConfiguration
    public init(accounts: BackendAccountLaunchAdapter, providers: BackendNativeProviders, configuration: BackendAccountConfiguration) {
        self.accounts = accounts; self.providers = providers; self.configuration = configuration
    }
    public func find(_ id: String) async throws -> BackendAccountProfile? { try await accounts.profiles.find(id) }
    public func managed(_ profile: BackendAccountProfile) async -> Bool { await accounts.profiles.managed(profile) }
    public func summaries() async throws -> [BackendAccountVaultSummary] { try await accounts.vault.summaries() }
    public func vaultUsable() async -> Bool { await accounts.vault.openState() == .ready }
    public func loginPath() async throws -> String { try await providers.loginPath() }
    public func binary(_ provider: String, path: String, refresh: Bool) async -> BackendNativeProviders.Binary { await providers.resolveBinary(provider, path: path, refresh: refresh) }
    public func recheck(_ profile: BackendAccountProfile) async throws { try await accounts.codex.capture(profile) }
    public func readJSON(_ file: URL) -> NativeRPCValue {
        guard let data = try? Data(contentsOf: file), let value = try? NativeRPCValue.parseJSON(data) else { return .null }; return value
    }
    public func nonEmptyFile(_ file: URL) -> Bool { (((try? FileManager.default.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? 0) > 0 }
    public func probeEnvironment(_ profile: BackendAccountProfile, provider: String, path: String) async throws -> [String: String] {
        var overrides: [String: String] = [:], shim: String?
        if !profile.system, provider == profile.provider, provider == "claude", await accounts.profiles.managed(profile) {
            overrides = try await accounts.broker.allocateAccount(profile).environment; shim = accounts.broker.shimDirectory
        } else if !profile.system, provider == profile.provider, provider == "codex", await accounts.profiles.managed(profile) { try await accounts.codex.settle(profile) }
        return BackendAppAccountSignInParsing.accountEnvironment(profile, provider: provider, inherited: configuration.inheritedEnvironment,
            path: path, vaultVariables: configuration.vaultVariables, overrides: overrides, shimDirectory: shim)
    }
}

/// Account probing uses the existing vault/profile/provider owners. Tokens
/// never cross this facade; Gemini's security call omits -w deliberately.
public actor BackendAppAccountSignInService {
    typealias BeginFlow = @Sendable (isolated BackendAccountSignInFlows, BackendAccountProfile,
        String, String, [String], [String: String], String) throws -> BackendAccountSignInFlow
    private let beginFlow: BeginFlow
    public static let channels: Set<String> = ["profiles:signin", "profiles:signout",
        // ACCOUNTS-SPEC §4a: sign in without a terminal (BackendAccountEasySignIn.swift).
        "profiles:signin-prepare", "profiles:signin-start", "profiles:signin-state", "profiles:signin-code", "profiles:signin-cancel"]
    private let flows = BackendAccountSignInFlows()
    private let dependencies: any BackendAppAccountSignInDependencies
    private let clock: any BackendAppSessionClock
    private let configuration: BackendAccountConfiguration
    private let executor: any BackendAppSessionCommandExecuting
    private let authorize: @Sendable (NativeRPCContext) throws -> Void
    private let authorizeRead: @Sendable (NativeRPCContext) throws -> Void
    private var cache: [String: BackendAppAccountSignInReport] = [:]
    private var arrivalStates: [BackendArrivalProgramSignIns.Requirement: String] = [:]
    private var arrivalObservers: [UUID: BackendArrivalProviderEvidence.Subscription] = [:]
    deinit { for subscription in arrivalObservers.values { subscription.finish() } }
    public init(accounts: BackendAccountLaunchAdapter, providers: BackendNativeProviders, configuration: BackendAccountConfiguration,
                executor: any BackendAppSessionCommandExecuting = BackendAppSessionCommandExecutor(),
                clock: any BackendAppSessionClock = BackendAppSessionSystemClock(),
                authorizeMetadata: @escaping @Sendable (NativeRPCContext) throws -> Void,
                authorizeMutation: @escaping @Sendable (NativeRPCContext) throws -> Void) {
        self.configuration = configuration; self.executor = executor; self.clock = clock
        beginFlow = Self.startFlow
        dependencies = BackendAppAccountSignInNativeDependencies(accounts: accounts, providers: providers, configuration: configuration)
        authorize = authorizeMutation; authorizeRead = authorizeMetadata
    }
    public init(dependencies: any BackendAppAccountSignInDependencies,
                executor: any BackendAppSessionCommandExecuting, clock: any BackendAppSessionClock,
                authorizeMetadata: @escaping @Sendable (NativeRPCContext) throws -> Void,
                authorizeMutation: @escaping @Sendable (NativeRPCContext) throws -> Void) {
        self.dependencies = dependencies; configuration = dependencies.configuration; self.executor = executor; self.clock = clock
        beginFlow = Self.startFlow
        authorize = authorizeMutation; authorizeRead = authorizeMetadata
    }
    init(dependencies: any BackendAppAccountSignInDependencies,
         executor: any BackendAppSessionCommandExecuting, clock: any BackendAppSessionClock,
         authorizeMetadata: @escaping @Sendable (NativeRPCContext) throws -> Void,
         authorizeMutation: @escaping @Sendable (NativeRPCContext) throws -> Void,
         beginFlow: @escaping BeginFlow) {
        self.dependencies = dependencies; configuration = dependencies.configuration; self.executor = executor; self.clock = clock
        self.beginFlow = beginFlow
        authorize = authorizeMutation; authorizeRead = authorizeMetadata
    }
    private static func startFlow(flows: isolated BackendAccountSignInFlows, profile: BackendAccountProfile,
        provider: String, runnable: String, arguments: [String], environment: [String: String], cwd: String) throws -> BackendAccountSignInFlow {
        try flows.begin(profile: profile, provider: provider, runnable: runnable, arguments: arguments, environment: environment, cwd: cwd)
    }
    public func resetCache() { cache.removeAll() }
    public func attachFlow(_ id: String, profileID: String) async throws {
        guard let flow = await flows.flow(id) else { throw BackendAppSessionError("That sign-in is no longer running.") }
        flow.attach(profileID: profileID)
    }
    public func rejectFlow(_ id: String, detail: String) async {
        if let flow = await flows.flow(id) { flow.reject(detail) }
    }
    public func hasFlow(_ id: String) async -> Bool { await flows.flow(id) != nil }
    private func unknown(_ profile: BackendAccountProfile, provider: String, detail: String, command: String = "") -> BackendAppAccountSignInReport {
        .init(profileId: profile.id, provider: provider, state: "unknown", account: nil, plan: nil, detail: detail, command: command, checkedAt: clock.now().timeIntervalSince1970 * 1000)
    }
    private func readJSON(_ file: URL) -> NativeRPCValue { dependencies.readJSON(file) }
    /// TS profiles-signin.ts `keptSignIn` (:439) over runtime.ts `vaultSignedIn`: answered from the vault, never
    /// by running the agent; nil when the vault cannot say (the agent's own answer is needed).
    private func kept(_ profile: BackendAccountProfile, provider: String, keptBy: BackendSessionSwitchKeptLogin.KeptBy, usable: Bool) async throws -> BackendAppAccountSignInReport? {
        guard provider == "claude", profile.provider == "claude", usable else { return nil }
        let summary = try await dependencies.summaries().first { $0.accountId == profile.id }
        guard let held = BackendSessionSwitchKeptLogin.signedIn(profile, kept: keptBy, held: summary?.held == true) else { return nil }
        let now = clock.now().timeIntervalSince1970 * 1000
        guard held else {
            return .init(profileId: profile.id, provider: provider, state: "signed-out", account: nil, plan: nil,
                detail: "Not signed in. Sign in to it here, and this app keeps the login.", command: "", checkedAt: now)
        }
        let oauth = readJSON(URL(fileURLWithPath: profile.configDir).appendingPathComponent(".claude.json"))["oauthAccount"]
        let answer = BackendAppAccountAuthAnswer(loggedIn: true,
            account: BackendAppAccountSignInParsing.text(oauth["emailAddress"]) ?? BackendAppAccountSignInParsing.text(oauth["organizationName"]), plan: summary?.plan)
        return .init(profileId: profile.id, provider: provider, state: "signed-in", account: answer.account, plan: answer.plan,
            detail: BackendAppAccountSignInParsing.describe(answer), command: "", checkedAt: now)
    }
    public func gemini() async -> BackendAppAccountGeminiSignIn {
        let env = configuration.inheritedEnvironment, directory = URL(fileURLWithPath: BackendAppAccountSignInParsing.geminiDirectory(environment: env, home: configuration.homeDirectory.path))
        let credentials = dependencies.nonEmptyFile(directory.appendingPathComponent("oauth_creds.json"))
        let keychain = await executor.run("/usr/bin/security", arguments: ["find-generic-password", "-s", "gemini-cli-oauth", "-a", "main-account"], environment: env, cwd: configuration.homeDirectory.path, timeoutMilliseconds: 3_000, maximumBytes: 256 * 1024)
        return BackendAppAccountSignInParsing.gemini(environment: env, accounts: readJSON(directory.appendingPathComponent("google_accounts.json")), settings: readJSON(directory.appendingPathComponent("settings.json")), credentialsFilePresent: credentials, keychainPresent: keychain.ok)
    }
    public func read(_ profile: BackendAccountProfile, provider requested: String? = nil, refresh: Bool = false) async -> BackendAppAccountSignInReport {
        let report = await readReport(profile, provider: requested, refresh: refresh)
        let key = BackendArrivalProgramSignIns.Requirement(provider: report.provider, profileId: report.profileId)
        if arrivalStates[key] != report.state {
            arrivalStates[key] = report.state
            arrivalChanged()
        }
        return report
    }
    private func readReport(_ profile: BackendAccountProfile, provider requested: String? = nil, refresh: Bool = false) async -> BackendAppAccountSignInReport {
        let provider = requested ?? profile.provider
        guard ["claude", "codex", "gemini"].contains(provider) else {
            return .init(profileId: profile.id, provider: provider, state: "unsupported", account: nil, plan: nil, detail: BackendAppAccountSignInParsing.unsupportedReason(provider), command: "", checkedAt: clock.now().timeIntervalSince1970 * 1000)
        }
        do {
            let managed = await dependencies.managed(profile)
            let usable = await dependencies.vaultUsable()
            let keptBy = BackendSessionSwitchKeptLogin.keptBy(profile, managed: managed, usable: usable)
            if let held = try await kept(profile, provider: provider, keptBy: keptBy, usable: usable) { return held }
            // TS readSignIn: an account the app keeps whose store is not open here is never probed.
            if let unavailable = BackendSessionSwitchKeptLogin.unavailable(keptBy) { return unknown(profile, provider: provider, detail: unavailable) }
            if profile.promised, !profile.system, !(await dependencies.managed(profile)) { return unknown(profile, provider: provider, detail: "The app-kept login is unavailable because its account directory is outside this app's managed accounts.") }
            let key = "\(provider):\(profile.id):\(profile.configDir)", now = clock.now().timeIntervalSince1970 * 1000
            if !refresh, let held = cache[key], now - held.checkedAt < Double(BackendAppAccountSignInParsing.cacheMilliseconds) { return held }
            if provider == "gemini" {
                let local = await gemini()
                let result = BackendAppAccountSignInReport(profileId: profile.id, provider: provider, state: local.signedIn ? "signed-in" : "signed-out", account: local.account, plan: local.method, detail: local.description, command: "", checkedAt: now)
                cache[key] = result; return result
            }
            guard let args = BackendAccountStrategies.strategy(provider)?.statusArgs else {
                return .init(profileId: profile.id, provider: provider, state: "unsupported", account: nil, plan: nil, detail: BackendAppAccountSignInParsing.unsupportedReason(provider), command: "", checkedAt: now)
            }
            let path = try await dependencies.loginPath(), binary = await dependencies.binary(provider, path: path, refresh: refresh)
            let command = BackendAccountStrategies.bin(provider) + " " + args.joined(separator: " ")
            guard let runnable = binary.runnable else {
                let result = unknown(profile, provider: provider, detail: Self.binaryProblem(binary), command: command); cache[key] = result; return result
            }
            let env = try await probeEnvironment(profile, provider: provider, path: path)
            let probe = await executor.run(runnable, arguments: args, environment: env, cwd: configuration.homeDirectory.path, timeoutMilliseconds: 10_000, maximumBytes: 256 * 1024)
            var result = BackendAppAccountSignInParsing.report(profileID: profile.id, provider: provider, command: command, probe: probe, now: clock.now().timeIntervalSince1970 * 1000)
            if result.state == "signed-out", provider == "claude" {
                result.remembered = BackendAccountTidy.rememberedEmail(readJSON(BackendAccountTidy.claudeStateFile(configDir: env["CLAUDE_CONFIG_DIR"], home: configuration.homeDirectory)))
            }
            cache[key] = result; return result
        } catch { return unknown(profile, provider: provider, detail: error.localizedDescription) }
    }
    public nonisolated static func binaryProblem(_ binary: BackendNativeProviders.Binary) -> String {
        // CONNECT-SKILLS: the screens that show this offer Install beside it (no terminal command, no Node.js).
        let label = BackendAccountProfile.providerLabel(binary.id)
        guard BackendAIToolInstallPlan.tools.contains(binary.id) else {
            return binary.broken ? "\(label) is installed\(binary.onPath.map { " at \($0)" } ?? "") but will not start." : "\(label) is not installed on this machine."
        }
        return binary.broken ? BackendAIToolInstallText.broken(label, at: binary.onPath) : BackendAIToolInstallText.missing(label)
    }
    private func probeEnvironment(_ profile: BackendAccountProfile, provider: String, path: String) async throws -> [String: String] {
        try await dependencies.probeEnvironment(profile, provider: provider, path: path)
    }
    public func signOut(_ id: String) async -> NativeRPCValue {
        func result(_ ok: Bool, _ message: String) -> NativeRPCValue { .object([.init("ok", .bool(ok)), .init("message", .string(message)), .init("session", .null)]) }
        do {
            guard let profile = try await dependencies.find(id) else { return result(false, "There is no such login on this computer any more.") }
            let provider = profile.provider, label = BackendAccountProfile.providerLabel(provider)
            guard let signOutArgs = BackendAccountStrategies.strategy(provider)?.signOutArgs else { return result(false, BackendAccountStrategies.strategy(provider)?.signOutNote ?? "This agent has no command to sign it out from here.") }
            let path = try await dependencies.loginPath(), binary = await dependencies.binary(provider, path: path, refresh: false)
            guard let runnable = binary.runnable else { return result(false, Self.binaryProblem(binary)) }
            let env = try await probeEnvironment(profile, provider: provider, path: path)
            _ = await executor.run(runnable, arguments: signOutArgs, environment: env, cwd: configuration.homeDirectory.path, timeoutMilliseconds: 10_000, maximumBytes: 256 * 1024)
            if provider == "codex", await dependencies.managed(profile) { try await dependencies.recheck(profile) }
            resetCache(); let after = await read(profile, refresh: true)
            if after.state == "signed-out" { return result(true, "\(label) is signed out on this computer.") }
            return result(false, after.state == "signed-in" ? "\(label) is still signed in on this computer." : "\(label) could not be confirmed signed out. \(after.detail)")
        } catch { return result(false, error.localizedDescription) }
    }
    public func invoke(_ channel: String, args: [NativeRPCValue], context: NativeRPCContext) async throws -> NativeRPCValue {
        let id = args.first?.string ?? ""
        switch channel {
        case "profiles:signin-prepare":
            try authorizeRead(context)
            guard BackendAccountStrategies.strategy(id)?.signInArgs != nil else { throw BackendAppSessionError("Choose Claude Code or Codex to sign in here.") }
            let path = try await dependencies.loginPath(), binary = await dependencies.binary(id, path: path, refresh: true)
            guard binary.runnable != nil else { throw BackendAppSessionError(Self.binaryProblem(binary)) }
            return .object([.init("ready", .bool(true))])
        case "profiles:signin":
            try authorizeRead(context)
            guard !id.isEmpty else { throw BackendAppSessionError("a profile id is required") }
            guard let profile = try await dependencies.find(id) else { throw BackendAppSessionError("no profile with id \(id)") }
            let options = args.count > 1 ? args[1] : .null
            let provider = options["provider"].string.flatMap { ["claude", "codex", "gemini", "shell"].contains($0) ? $0 : nil }
            return await read(profile, provider: provider, refresh: options["refresh"].bool == true).wireValue
        case "profiles:signin-start":
            // [account id, {email?}] → the AI's own sign-in command, run by the app for this account.
            try authorize(context)
            guard !id.isEmpty, let profile = try await dependencies.find(id) else { throw BackendAppSessionError("There is no such account on this computer any more.") }
            let provider = profile.provider
            let options = args.count > 1 ? args[1] : .null
            // 11 Oct (Asad's Mac: Claude Code back on its first-run screen, its login changed): the app
            // runs an AI's sign-in ONLY for an account that lives in a folder the app itself made, and
            // never on its own for this Mac's own login or a folder he already had (~/.claude included).
            // 4 Nov (Asad: Sign in on this Mac's own login "opens a new chat session instead of taking me
            // somewhere where I can sign in"): this Mac's own login is signed in here only when the person
            // pressed its Sign in and confirmed that it is the Mac's own login (`ownLogin`), and only in
            // the AI's own folder for it (BackendAccountOwnLogin.pinned).
            let ownLogin = profile.system && options["ownLogin"].bool == true
            let appFolder = profile.system ? false : await dependencies.managed(profile)
            guard ownLogin || appFolder else {
                let label = BackendAccountProfile.providerLabel(provider)
                throw BackendAppSessionError(profile.system
                    ? "This is this Mac’s own \(label) login. Press Sign in on its row in Settings › Coding AIs to sign it in."
                    : "This account uses a folder of your own, so Terminal Deck does not sign it in for you: sign in inside \(label) itself.")
            }
            guard var arguments = BackendAccountStrategies.strategy(provider)?.signInArgs else {
                throw BackendAppSessionError(BackendAccountProfile.providerLabel(provider) + " signs in inside a session. Use Sign in on its row.")
            }
            if provider == "claude", let email = BackendAppAccountSignInParsing.text(options["email"]), email.utf8.count <= 254,
               email.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil { arguments += ["--email", email] }
            let path = try await dependencies.loginPath(), binary = await dependencies.binary(provider, path: path, refresh: true)
            guard let runnable = binary.runnable else { throw BackendAppSessionError(Self.binaryProblem(binary)) }
            var env = try await probeEnvironment(profile, provider: provider, path: path)
            // This Mac's own login signs in as itself: no token or API key from the app's surroundings rides along.
            if ownLogin { for name in BackendAccountOwnLogin.overrides { env[name] = nil } }
            // Started only when the command is pinned to this account's own folder.
            guard let key = BackendAccountStrategies.strategy(provider)?.configEnv, !profile.configDir.isEmpty,
                  ownLogin ? BackendAccountOwnLogin.pinned(profile, environment: env, key: key, home: configuration.homeDirectory)
                           : env[key].map({ URL(fileURLWithPath: $0).standardizedFileURL.path == URL(fileURLWithPath: profile.configDir).standardizedFileURL.path }) == true else {
                throw BackendAppSessionError("The sign-in was not started: this account’s own folder could not be set for it.")
            }
            return try await backendArrivalBeginSignIn(flows: flows, action: BackendArrivalProviderEvidence.action,
                profile: profile, provider: provider, runnable: runnable, arguments: arguments,
                environment: env, cwd: configuration.homeDirectory.path, rpc: context, authorize: authorize, begin: beginFlow).wire
        case "profiles:signin-state":
            try authorizeRead(context)
            guard let flow = await flows.flow(id) else { throw BackendAppSessionError("That sign-in is no longer running.") }
            // 18 Oct (#513): [flow, {after: revision, wait: seconds}] answers when the sign-in changes (at most 20 s),
            // so a sheet is told at once instead of asking every second. Without `after` it answers now.
            let options = args.count > 1 ? args[1] : .null
            if let after = options["after"].number, after >= 0, after < 1e9 {
                await flow.waitForChange(after: Int(after), seconds: min(max(options["wait"].number ?? 15, 0), 20))
            }
            if flow.takeSettled() {
                // The login is in: let Codex's be kept by the app, and forget the old "signed out" answer.
                if let profile = try? await dependencies.find(flow.profileID), flow.provider == "codex", await dependencies.managed(profile) {
                    try? await dependencies.recheck(profile)
                }
                resetCache()
                if let profile = try? await dependencies.find(flow.profileID) {
                    let report = await read(profile, refresh: true)
                    if report.state == "signed-in" { flow.confirmSuccess(); arrivalChanged() }
                    else { flow.reject("The AI did not confirm this login. Press Try Again to sign in.") }
                } else { flow.reject("This account is no longer available. Click Add account to start again.") }
            }
            return flow.wire
        case "profiles:signin-code":
            try authorize(context)
            guard let flow = await flows.flow(id) else { throw BackendAppSessionError("That sign-in is no longer running.") }
            guard try flow.submit(code: args.count > 1 ? args[1].string ?? "" : "") else { throw BackendAppSessionError("Paste the code from the sign-in page.") }
            return flow.wire
        case "profiles:signin-cancel":
            try authorize(context)
            if let flow = await flows.flow(id) {
                flow.cancel()
                for _ in 0..<100 where flow.isRunning { try await Task.sleep(for: .milliseconds(20)) }
                guard !flow.isRunning else { throw BackendAppSessionError("The sign-in is still closing. Press Cancel again in a moment.") }
                return flow.wire
            }
            return .object([.init("state", .string("cancelled"))])
        case "profiles:signout":
            try authorize(context)
            guard !id.isEmpty else { return .object([.init("ok", .bool(false)), .init("message", .string("That is not an account.")), .init("session", .null)]) }
            return await signOut(id)
        default: throw BackendAppSessionError("The native sign-in facade does not handle this channel.")
        }
    }

    public func arrivalRequirements(entries: [ArrivalEntry], rpc: NativeRPCContext) async throws -> [BackendArrivalProgramSignIns.Requirement] {
        try authorizeRead(rpc)
        try Task.checkCancellation()
        let requirements = try BackendArrivalProviderEvidence.candidates(entries)
        for requirement in requirements {
            _ = try await arrivalProfile(requirement, rpc: rpc)
        }
        try authorizeRead(rpc)
        try Task.checkCancellation()
        return requirements
    }

    private func arrivalProfile(_ requirement: BackendArrivalProgramSignIns.Requirement,
        rpc: NativeRPCContext) async throws -> BackendAccountProfile {
        try authorizeRead(rpc)
        try Task.checkCancellation()
        guard ["claude", "codex", "gemini"].contains(requirement.provider), !requirement.profileId.isEmpty,
            !requirement.profileId.contains(where: { $0.isNewline || $0 == "\0" }) else {
            throw BackendArrivalProviderEvidence.Failure.profileUnavailable
        }
        let found: BackendAccountProfile?
        do {
            if let scope = BackendArrivalProviderEvidence.readScope {
                try BackendArrivalProviderEvidence.sameRPC(scope.rpc, rpc)
                try BackendArrivalProviderEvidence.requireScope(scope, requirement: requirement, subject: scope.subject)
                guard let owner = dependencies as? any BackendArrivalProviderCredentialOwning else {
                    throw BackendArrivalProviderEvidence.Failure.providerEvidenceUnavailable
                }
                found = try await owner.arrivalProfile(requirement, scope: scope)
                try scope.withCurrentGrant {}
            } else { found = try await dependencies.find(requirement.profileId) }
        }
        catch is CancellationError { throw CancellationError() }
        catch { throw BackendArrivalProviderEvidence.Failure.profileUnavailable }
        guard let profile = found,
            profile.id == requirement.profileId, profile.provider == requirement.provider else {
            throw BackendArrivalProviderEvidence.Failure.profileUnavailable
        }
        try authorizeRead(rpc)
        try Task.checkCancellation()
        return profile
    }

    public func arrivalInspection(_ requirement: BackendArrivalProgramSignIns.Requirement,
        rpc: NativeRPCContext) async throws -> BackendArrivalProgramSignIns.Inspection {
        let profile = try await arrivalProfile(requirement, rpc: rpc)
        let state: BackendArrivalProviderEvidence.Credential.State
        let scope = BackendArrivalProviderEvidence.readScope
        if scope == nil {
            let report = await read(profile, refresh: true)
            guard try await arrivalProfile(requirement, rpc: rpc) == profile else {
                throw BackendArrivalProviderEvidence.Failure.credentialChanged
            }
            if report.state == "signed-in" { return .signedIn }
            state = .init(rawValue: report.state) ?? .unknown
        } else {
            // The scoped owner below supplies status and evidence together.
            // The legacy probe can read all vault summaries before filtering.
            state = .unknown
        }
        // Status is evidence of completion, never of credential portability.
        guard let owner = dependencies as? any BackendArrivalProviderCredentialOwning else { return .unavailable }
        let credential: BackendArrivalProviderEvidence.Credential
        do { credential = try await owner.arrivalCredential(profile: profile, rpc: rpc, scope: scope) }
        catch is CancellationError { throw CancellationError() }
        catch { return .unavailable }
        try credential.validate(for: profile)
        guard try await arrivalProfile(requirement, rpc: rpc) == profile else {
            throw BackendArrivalProviderEvidence.Failure.credentialChanged
        }
        let currentState = scope == nil ? state : credential.state
        if currentState == .signedIn { return .signedIn }
        switch credential.kind {
        case .portable: return .safeCredentialsWaiting
        case .notRequired: return .notRequired
        case .machineBoundRotating:
            return currentState == .signedOut ? .deviceBoundRotatingSignIn : .unavailable
        case .unavailable: return .unavailable
        }
    }

    public func arrivalAuthorize(_ requirement: BackendArrivalProgramSignIns.Requirement,
        rpc: NativeRPCContext) async throws -> Bool {
        try authorize(rpc)
        let profile = try await arrivalProfile(requirement, rpc: rpc)
        // Arrival has no ownLogin confirmation token and no Gemini command.
        // A nativeApp context or an approved MCP call cannot fabricate either.
        guard !profile.system, BackendAccountStrategies.strategy(profile.provider)?.signInArgs != nil else { return false }
        let managed = await dependencies.managed(profile)
        guard try await arrivalProfile(requirement, rpc: rpc) == profile else {
            throw BackendArrivalProviderEvidence.Failure.credentialChanged
        }
        try authorize(rpc)
        return managed
    }

    public func arrivalOpen(_ requirement: BackendArrivalProgramSignIns.Requirement, rpc: NativeRPCContext,
        authority: BackendArrivalW4AI.Authority, scope: BackendArrivalB10Scope) async throws {
        try BackendArrivalProviderEvidence.sameRPC(scope.rpc, rpc)
        try BackendArrivalProviderEvidence.requireScope(scope, requirement: requirement, subject: authority.subject)
        try scope.withCurrentGrant {}
        try await authority.check()
        let profile = try await arrivalProfile(requirement, rpc: rpc)
        guard !profile.system else { throw BackendArrivalProviderEvidence.Failure.ownLoginConfirmationRequired }
        guard BackendAccountStrategies.strategy(profile.provider)?.signInArgs != nil else {
            throw BackendArrivalProviderEvidence.Failure.unsupportedAction
        }
        guard try await arrivalInspection(requirement, rpc: rpc) == .deviceBoundRotatingSignIn else { return }
        guard let owner = dependencies as? any BackendArrivalProviderCredentialOwning else {
            throw BackendArrivalProviderEvidence.Failure.providerEvidenceUnavailable
        }
        let credential: BackendArrivalProviderEvidence.Credential
        do { credential = try await owner.arrivalCredential(profile: profile, rpc: rpc, scope: scope) }
        catch is CancellationError { throw CancellationError() }
        catch { throw BackendArrivalProviderEvidence.Failure.providerEvidenceUnavailable }
        try credential.validate(for: profile)
        if credential.state == .signedIn { return }
        guard credential.kind == .machineBoundRotating, credential.state == .signedOut else {
            throw BackendArrivalProviderEvidence.Failure.credentialChanged
        }
        guard try await arrivalAuthorize(requirement, rpc: rpc) else {
            throw BackendArrivalProviderEvidence.Failure.profileReservationUnavailable
        }
        try scope.withCurrentGrant {}
        try await authority.check()
        let action = BackendArrivalProviderEvidence.Action(authority: authority, scope: scope, rpc: rpc,
            profile: profile, credential: credential, owner: owner)
        _ = try await BackendArrivalProviderEvidence.$action.withValue(action) {
            try await self.invoke("profiles:signin-start", args: [.string(requirement.profileId)], context: rpc)
        }
    }

    public func arrivalObservation(lifetime: CloudArrivalWriteLifetime) throws -> BackendArrivalW4AI.Observation {
        try lifetime.check()
        let id = UUID()
        let subscription = BackendArrivalProviderEvidence.Subscription(lifetime: lifetime)
        arrivalObservers[id] = subscription
        // No forwarding task, native watcher, or provider process is acquired.
        // Finishing and removing the exact continuation is the entire drain.
        return .init(events: subscription.events, cancel: { [weak self] in
            subscription.finish()
            await self?.arrivalCancelObservation(id)
        })
    }

    private func arrivalCancelObservation(_ id: UUID) {
        arrivalObservers.removeValue(forKey: id)?.finish()
    }

    private func arrivalChanged() {
        for (id, subscription) in arrivalObservers {
            do {
                try subscription.emit()
            } catch {
                arrivalObservers.removeValue(forKey: id)?.finish()
            }
        }
    }
}


extension BackendAppAccountSignInService {
    /// The released protected source asks the existing provider owner for evidence of an
    /// exception. A token's expiry or refresh field cannot invent device binding.
    public func releasedCredentialKind(profile: BackendAccountProfile, rpc: NativeRPCContext) async throws -> BackendArrivalProviderEvidence.Credential.Kind? {
        try authorizeRead(rpc)
        guard let owner = dependencies as? any BackendArrivalProviderCredentialOwning else { return nil }
        let credential = try await owner.arrivalCredential(profile: profile, rpc: rpc, scope: nil)
        try credential.validate(for: profile)
        try authorizeRead(rpc)
        return credential.kind
    }
}
