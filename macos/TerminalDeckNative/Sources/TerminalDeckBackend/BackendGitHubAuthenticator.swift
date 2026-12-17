import Darwin
import Foundation
import TerminalDeckNativeCore

/// One host-owned login, shared by native channels, Git commands and remote
/// feature suppliers. Constructor performs no network, credential or file IO.
public actor BackendGitHubAuthenticator {
    public typealias Resolver = @Sendable (String) async -> NativeRPCValue
    public nonisolated let host: String
    public nonisolated let appConfigured: Bool
    public nonisolated let installURL: String?
    private let file: URL, environment: [String: String]
    private let http: any BackendGitHubHTTPFetching, tools: any BackendGitHubToolRunning
    private let now: @Sendable () -> Double
    private let sleep: @Sendable (Double) async throws -> Void
    private let resolveRepo: Resolver, resolveBranch: Resolver
    private let changed: @Sendable () async -> Void
    private let clientID: String?
    private var loaded = false, stored: NativeRPCValue?
    private enum Renewal: Sendable { case renewed(String), refused, failed(NativeRPCValue) }
    private var renewal: Task<Renewal, Never>?
    private var cached: (at: Double, value: NativeRPCValue)?
    private var accessCache: (at: Double, token: String, value: NativeRPCValue)?
    private var generation = 0
    private struct Flow: Sendable { let id: UUID; let prompt: NativeRPCValue; let task: Task<Void, Never> }
    private var flow: Flow?
    private var lastFlowFailure: NativeRPCValue?
    private struct ArrivalSource: Sendable {
        let lifetime: CloudArrivalWriteLifetime
        let stateRoot: URL
        let requireWriter: @Sendable () throws -> Void
        let deleteGate: @Sendable () async -> Bool
        let serviceClock: @Sendable () async -> Int64?
    }
    private var arrivalConfiguration: ArrivalSource?
    // The keeper retains its actual writer. A weak back-reference avoids retaining a sealed graph.
    private weak var arrivalKeeper: BackendProjectSecretFilesSavedDeleteOwner?
    private var preparingArrivalSource = false
    public init(dataDirectory: URL, environment: [String: String], host: String? = nil,
                registration: BackendGitHubAppRegistration = .shipping,
                http: any BackendGitHubHTTPFetching = BackendGitHubURLSessionHTTP(), tools: any BackendGitHubToolRunning,
                now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 },
                sleep: @escaping @Sendable (Double) async throws -> Void = { milliseconds in try await Task.sleep(for: .milliseconds(milliseconds)) },
                resolveRepo: @escaping Resolver, resolveBranch: @escaping Resolver = { _ in .null },
                onAuthChanged: @escaping @Sendable () async -> Void = {}) throws {
        guard dataDirectory.isFileURL, dataDirectory.path.hasPrefix("/"), !dataDirectory.path.contains("\0") else { throw NativeRPCError.invalidArguments("GitHub storage needs an absolute data directory") }
        self.file = dataDirectory.appendingPathComponent("github/auth.json")
        self.environment = environment; self.http = http; self.tools = tools; self.now = now; self.sleep = sleep
        self.resolveRepo = resolveRepo; self.resolveBranch = resolveBranch; changed = onAuthChanged
        let value = (host ?? environment["GH_HOST"] ?? "github.com").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.host = value.isEmpty ? "github.com" : value
        let registration = BackendGitHubAppRegistration.resolve(environment: environment, built: registration)
        clientID = registration.clientID; appConfigured = clientID != nil; installURL = registration.installURL(host: self.host)
    }
    public static func probeEnvironment(_ environment: [String: String]) -> [String: String] {
        var result = environment
        for key in ["GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"] { result[key] = nil }
        return toolEnvironment(result)
    }
    public static func toolEnvironment(_ environment: [String: String], token: String? = nil) -> [String: String] {
        var result = environment
        if let token { result["GH_TOKEN"] = token }
        for (key, value) in ["LC_ALL": "C", "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "GH_PAGER": "cat", "NO_COLOR": "1", "CLICOLOR": "0"] { result[key] = value }
        return result
    }
    public static func parseScopes(_ header: String?) -> [String] { (header ?? "").components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty } }
    private func envToken() -> String? {
        for name in ["GH_TOKEN", "GITHUB_TOKEN"] { let value = (environment[name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines); if !value.isEmpty { return value } }
        return nil
    }
    private func readStored() -> NativeRPCValue? {
        if loaded { return stored }; loaded = true
        // Same byte schema as TS: legacy missing clientKind remains OAuth.
        if let data = try? BackendAccountFiles.boundedRead(file, maximum: Int.max), let value = try? NativeRPCValue.parseJSON(data, maximumBytes: Int.max), let token = value["token"].string, !token.isEmpty { stored = value }
        return stored
    }
    /// Strict saved-file read for Cloud. A damaged file is not an empty account;
    /// environment and CLI credentials never enter this path.
    nonisolated static func cloudValidate(_ value: NativeRPCValue, host: String) throws {
        guard value.fields != nil, value["host"].string == host,
              value["version"] == .missing || value["version"].number == 1,
              let token = value["token"].string, !token.isEmpty, token.utf8.count <= 65_536,
              token.rangeOfCharacter(from: .controlCharacters) == nil else { throw CloudFailure.invalidRequest }
        if let refresh = value["refreshToken"].string {
            guard refresh.utf8.count <= 65_536, refresh.rangeOfCharacter(from: .controlCharacters) == nil else { throw CloudFailure.invalidRequest }
        }
    }
    func cloudSavedCredential() throws -> NativeRPCValue? {
        guard let bytes = try BackendAccountFiles.boundedRead(file, maximum: Int.max) else { return nil }
        let value = try NativeRPCValue.parseJSON(bytes, maximumBytes: Int.max)
        try Self.cloudValidate(value, host: host)
        return value
    }
    func cloudHasLocalCredential() throws -> Bool { if envToken() != nil { return true }; return try cloudSavedCredential() != nil }
    func cloudMergeCredential(_ incoming: NativeRPCValue, requireWriter: @Sendable () throws -> Void) async throws -> CloudApplyStatus {
        try Self.cloudValidate(incoming, host: host)
        // A live login/refresh owns its result; never race it with an import.
        guard flow == nil, renewal == nil else { throw CloudFailure.unavailable }
        let outcome = try BackendArrivalW3Keys.withCurrentOwnerMutation {
            try requireWriter()
            if envToken() != nil { return CloudApplyStatus.keptBoth }
            if let local = try cloudSavedCredential() {
                return try sameCredential(local, incoming) ? .alreadyPresent : .keptBoth
            }
            try commitStored(incoming)
            return .applied
        }
        if outcome == .applied { await changed() }
        return outcome
    }
    public func secrets() -> [String] { [envToken(), readStored()?["token"].string, readStored()?["refreshToken"].string].compactMap { $0 } }
    public func scrubSecrets(_ text: String) -> String {
        var out = text
        for secret in secrets() where secret.utf16.count >= 8 { out = out.replacingOccurrences(of: secret, with: "[redacted]") }
        return out
    }
    public func toolToken() -> String? { envToken() == nil ? readStored()?["token"].string : nil }
    /// Internal credential supplier only. Never register this as a UI channel.
    public func gitCredential() -> (username: String, password: String)? {
        if let token = envToken() { return (readStored()?["login"].string ?? "x-access-token", token) }
        guard let credential = readStored(), let token = credential["token"].string, !token.isEmpty else { return nil }
        let login = credential["login"].string ?? ""
        return (login.isEmpty ? "x-access-token" : login, token)
    }
    private func sameCredential(_ lhs: NativeRPCValue, _ rhs: NativeRPCValue) throws -> Bool {
        try CloudSecretsCanonical.encode(CloudValue(lhs)) == CloudSecretsCanonical.encode(CloudValue(rhs))
    }
    /// Called only inside the actual actor's synchronous commit and the current owner fences.
    private func commitStored(_ credential: NativeRPCValue) throws {
        // Compare against the bytes actually written: a field with no value (an older file without scopes) is left out
        // of the file, and comparing it to the in-memory value would fail the renewal and then delete the sign-in.
        let bytes = try credential.encodedJSON(pretty: true), written = try NativeRPCValue.parseJSON(bytes, maximumBytes: Int.max)
        try BackendAccountFiles.writeAtomic(bytes, to: file)
        guard let saved = try cloudSavedCredential(), try sameCredential(saved, written) else { throw CloudFailure.checksumMismatch }
        stored = written; loaded = true; generation += 1; cached = nil; accessCache = nil
        arrivalKeeper?.arrivalSourceChanged()
    }
    private func writeStored(_ credential: NativeRPCValue, notify: Bool = true) async throws {
        try BackendArrivalW3Keys.withCurrentOwnerMutation { try commitStored(credential) }
        if notify { await changed() }
    }
    private func clearStored() async throws {
        // A failed deletion cannot be presented as successful disconnection.
        try BackendArrivalW3Keys.withCurrentOwnerMutation { try commitClearStored() }
        await changed()
    }
    private func commitClearStored() throws {
        if try BackendAccountFiles.boundedRead(file, maximum: Int.max) != nil {
            try FileManager.default.removeItem(at: file)
            let directory = Darwin.open(file.deletingLastPathComponent().path, O_RDONLY | O_CLOEXEC)
            guard directory >= 0 else { throw CloudFailure.unavailable }
            defer { Darwin.close(directory) }
            guard fsync(directory) == 0 else { throw CloudFailure.unavailable }
        }
        guard try BackendAccountFiles.boundedRead(file, maximum: Int.max) == nil else { throw CloudFailure.checksumMismatch }
        stored = nil; loaded = true; generation += 1; cached = nil; accessCache = nil
        arrivalKeeper?.arrivalSourceChanged()
    }
    private func fail(_ kind: String, _ message: String, detail: String = "", token: String? = nil, action: String? = nil) -> NativeRPCValue {
        BackendGitHubRules.failure(kind, message, action, detail: detail, secrets: secrets() + (token.map { [$0] } ?? []), broad: true)
    }
    private func gh(_ args: [String]) async throws -> BackendGitOutcome {
        try await tools.run(tool: "gh", arguments: args, cwd: nil, environment: Self.probeEnvironment(environment), timeoutMilliseconds: 10_000, maximumBytes: 2 * 1024 * 1024)
    }
    /// Asked again on every status refresh, so a CLI installed while the app runs is seen; a probe that cannot run counts as not installed.
    public func ghInstalled() async -> Bool {
        guard let result = try? await gh(["--version"]) else { return false }
        return !result.missing
    }
    private func ghToken() async -> String? {
        guard let result = try? await gh(["auth", "token", "--hostname", host]), result.ok else { return nil }
        let token = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines); return token.isEmpty ? nil : token
    }
    private func identify(_ token: String) async -> NativeRPCValue {
        do {
            let response = try await http.fetch(url: BackendGitHubRepositories.apiRoot(host) + "/user", method: "GET", headers: BackendGitHubRepositories.headers(token: token), body: nil, timeoutMilliseconds: 15_000)
            if response.status == 401 { return fail("auth-expired", "GitHub rejected this sign-in — the token has expired or been revoked.", detail: response.body, token: token) }
            if response.status == 403 && BackendGitHubRules.matches(response.body, "rate limit") { return fail("rate-limited", "GitHub’s API rate limit is exhausted, so the sign-in could not be checked. It resets within the hour.", detail: response.body, token: token) }
            guard response.ok else { return fail("error", "GitHub answered HTTP \(response.status) when asked who this sign-in belongs to.", detail: response.body, token: token) }
            guard let raw = try? NativeRPCValue.parseJSON(Data(response.body.utf8)), let login = raw["login"].string else { return fail("error", "GitHub returned an account it did not name.", detail: response.body, token: token) }
            let name = raw["name"].string
            let identity = BackendGitHubRules.object([("login", .string(login)), ("name", BackendGitHubRules.text(name?.isEmpty == false ? name : nil)), ("htmlUrl", .string(raw["html_url"].string ?? "https://\(host)/\(login)")), ("avatarUrl", BackendGitHubRules.text(raw["avatar_url"].string))])
            return BackendGitHubRules.object([("ok", .bool(true)), ("identity", identity), ("scopes", .array(Self.parseScopes(response.header("x-oauth-scopes")).map(NativeRPCValue.string))), ("scopesReported", .bool(response.header("x-oauth-scopes") != nil))])
        } catch {
            return BackendGitHubRepositories.timedOut(error) ? fail("timeout", "GitHub did not answer in time.") : fail("network-down", "Could not reach \(host) — check your connection.", detail: error.localizedDescription, token: token)
        }
    }
    private func access(_ token: String, kind: String) async -> NativeRPCValue {
        if let cached = accessCache, now() - cached.at < 300_000, cached.token == token { return cached.value }
        let revision = generation
        let value = await BackendGitHubRepositories.read(token: token, host: host, kind: kind, http: http, secrets: secrets() + [token], now: now)
        if value["ok"].bool == true && revision == generation { accessCache = (now(), token, value) }
        return value
    }
    private func check(_ token: String, kind: String) async -> NativeRPCValue {
        async let identity = identify(token)
        async let repositories = access(token, kind: kind)
        let (checked, repos) = await (identity, repositories)
        return checked["ok"].bool == true ? checked.setting("access", repos) : checked
    }
    private func base(installed: Bool) -> NativeRPCValue {
        BackendGitHubRules.object([("connected", .bool(false)), ("source", .null), ("host", .string(host)), ("identity", .null), ("scopes", .array([])), ("scopesReported", .bool(false)), ("ghInstalled", .bool(installed)), ("credentialKind", .null), ("appConfigured", .bool(appConfigured)), ("installUrl", BackendGitHubRules.text(installURL)), ("disconnect", .null), ("pending", .null), ("failure", .null), ("expiredCredentialRemoved", .bool(false)), ("repo", .null), ("branch", .null), ("access", .null)])
    }
    private func connection() async -> NativeRPCValue {
        let installed = await ghInstalled(), initial = base(installed: installed)
        func connected(_ checked: NativeRPCValue, source: String, kind: String, disconnect: String?) -> NativeRPCValue {
            initial.merging(checked.removing("ok")).merging(BackendGitHubRules.object([("connected", .bool(true)), ("source", .string(source)), ("credentialKind", .string(kind)), ("disconnect", BackendGitHubRules.text(disconnect))]))
        }
        if let token = envToken() {
            let checked = await check(token, kind: "oauth")
            if checked["ok"].bool == true { return connected(checked, source: "environment", kind: "oauth", disconnect: nil) }
            return initial.setting("failure", checked.setting("message", .string((checked["message"].string ?? "") + " It came from the GH_TOKEN environment variable.")).setting("action", .null))
        }
        var removed = false
        if let stored = readStored(), var token = stored["token"].string {
            let kind = stored["clientKind"].string ?? "oauth"
            var expired = false
            // GitHub App sign-ins last eight hours: renew shortly before that, and delete only when GitHub refuses the renewal.
            if let expiry = stored["expiresAt"].number, now() >= expiry - Self.renewAhead {
                switch await renew() {
                case .renewed(let fresh): token = fresh
                case .failed(let failure) where now() >= expiry: return initial.setting("failure", failure)
                case .refused where now() >= expiry: expired = true
                case .failed, .refused: break
                }
            }
            let checked: NativeRPCValue
            if expired { checked = fail("auth-expired", "The GitHub sign-in this app stored has expired.") }
            else { checked = await check(token, kind: kind) }
            if checked["ok"].bool == true { return connected(checked, source: "device-flow", kind: kind, disconnect: installed ? "Deletes the sign-in this app stored. The GitHub CLI in your terminal keeps its own." : "Deletes the sign-in this app stored.") }
            if checked["kind"].string == "auth-expired" {
                do { try await clearStored(); removed = true }
                catch { return initial.setting("failure", fail("error", "The expired GitHub sign-in could not be removed.", detail: error.localizedDescription, token: token)) }
            } else { return initial.setting("failure", checked) }
        }
        let withRemoval = initial.setting("expiredCredentialRemoved", .bool(removed))
        if installed, let token = await ghToken() {
            let checked = await check(token, kind: "oauth")
            if checked["ok"].bool == true { return connected(checked, source: "gh-cli", kind: "oauth", disconnect: "Signs the GitHub CLI out on this machine, so your terminal is signed out too.").setting("expiredCredentialRemoved", .bool(removed)) }
            return withRemoval.setting("failure", checked)
        }
        let message = !appConfigured ? BackendGitHubAppRegistration.unconfiguredReason : installed ? "Connect here, or run gh auth login in a terminal — either one works." : "Connect here; the GitHub CLI is not needed to sign in."
        return withRemoval.setting("failure", fail("not-authenticated", message, action: installed ? "gh auth login" : nil))
    }
    public func status(cwd: String? = nil, refresh: Bool = false, foldFlowFailure: Bool = false) async -> NativeRPCValue {
        let revision = generation
        var value: NativeRPCValue
        if !refresh, let cached, now() - cached.at < 60_000 { value = cached.value }
        else {
            value = await connection()
            if value["connected"].bool == true, value["access"]["ok"].bool != false, revision == generation { cached = (now(), value) }
        }
        if let cwd, !cwd.isEmpty {
            async let repo = resolveRepo(cwd); async let branch = resolveBranch(cwd)
            let (r, b) = await (repo, branch); value = value.setting("repo", r).setting("branch", b)
        }
        value = value.setting("pending", flow?.prompt ?? .null)
        if foldFlowFailure, value["connected"].bool != true, let lastFlowFailure { value = value.setting("failure", lastFlowFailure) }
        return value
    }
    private static let formCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
    static func form(_ fields: [(String, String)]) -> String { fields.map { ($0.0.addingPercentEncoding(withAllowedCharacters: formCharacters) ?? "") + "=" + ($0.1.addingPercentEncoding(withAllowedCharacters: formCharacters) ?? "") }.joined(separator: "&") }
    private static let formHeaders = ["Accept": "application/json", "Content-Type": "application/x-www-form-urlencoded", "User-Agent": "terminaldeck"]
    public func connect() async -> NativeRPCValue {
        if let flow { return flow.prompt }
        guard let clientID else { return fail("auth-unavailable", BackendGitHubAppRegistration.unconfiguredReason) }
        let response: BackendGitHubHTTPResponse
        do { response = try await http.fetch(url: "https://\(host)/login/device/code", method: "POST", headers: Self.formHeaders, body: Self.form([("client_id", clientID)]), timeoutMilliseconds: 15_000) }
        catch { return BackendGitHubRepositories.timedOut(error) ? fail("timeout", "GitHub did not answer in time.") : fail("network-down", "Could not reach \(host) — check your connection.", detail: error.localizedDescription) }
        let parsed = try? NativeRPCValue.parseJSON(Data(response.body.utf8))
        guard response.ok, let device = parsed?["device_code"].string, !device.isEmpty, let user = parsed?["user_code"].string, !user.isEmpty else { return fail("auth-unavailable", "GitHub would not start a sign-in for GitHub App client \(clientID). Check the app still exists and has Enable Device Flow ticked.", detail: response.body) }
        if let flow { return flow.prompt } // Collapse overlapping Connect calls.
        let interval = max(1, parsed?["interval"].number ?? 5) * 1000
        let prompt = BackendGitHubRules.object([("userCode", .string(user)), ("verificationUri", .string(parsed?["verification_uri"].string ?? "https://\(host)/login/device")), ("expiresAt", .number(now() + max(60, parsed?["expires_in"].number ?? 900) * 1000)), ("installUrl", BackendGitHubRules.text(installURL))])
        let id = UUID()
        let task = Task { await self.poll(device: device, prompt: prompt, clientID: clientID, interval: interval, id: id) }
        flow = Flow(id: id, prompt: prompt, task: task)
        return prompt
    }
    private func poll(device: String, prompt: NativeRPCValue, clientID: String, interval: Double, id: UUID) async {
        defer { if flow?.id == id { flow = nil } }
        var wait = interval
        while !Task.isCancelled, flow?.id == id {
            do { try await sleep(wait) } catch { return }
            guard !Task.isCancelled, flow?.id == id else { return }
            if now() >= (prompt["expiresAt"].number ?? 0) { lastFlowFailure = codeExpired(); return }
            let response: BackendGitHubHTTPResponse
            do {
                response = try await http.fetch(url: "https://\(host)/login/oauth/access_token", method: "POST", headers: Self.formHeaders, body: Self.form([("client_id", clientID), ("device_code", device), ("grant_type", "urn:ietf:params:oauth:grant-type:device_code")]), timeoutMilliseconds: 0)
            } catch {
                guard !Task.isCancelled, flow?.id == id else { return }
                lastFlowFailure = fail("network-down", "Could not reach \(host) — check your connection.", detail: error.localizedDescription); continue
            }
            guard !Task.isCancelled, flow?.id == id else { return }
            let parsed = try? NativeRPCValue.parseJSON(Data(response.body.utf8))
            if response.ok, let token = parsed?["access_token"].string, !token.isEmpty {
                let checked = await identify(token)
                guard !Task.isCancelled, flow?.id == id else { return }
                guard checked["ok"].bool == true else { lastFlowFailure = checked; return }
                let credential = credential(parsed ?? .null, token: token, login: checked["identity"]["login"], scopes: checked["scopes"])
                do { try await writeStored(credential); lastFlowFailure = nil }
                catch { lastFlowFailure = fail("not-authenticated", "GitHub signed you in, but this Mac would not store the credential safely, so it was not saved.", detail: error.localizedDescription, token: token) }
                return
            }
            switch parsed?["error"].string {
            case "authorization_pending": continue
            case "slow_down": wait = max(1, parsed?["interval"].number ?? ceil(wait / 1000) + 5) * 1000
            case "expired_token": lastFlowFailure = codeExpired(); return
            case "access_denied": lastFlowFailure = fail("auth-declined", "The sign-in was refused on GitHub. Nothing was changed."); return
            default: lastFlowFailure = fail("error", parsed?["error_description"].string ?? "GitHub refused the sign-in and did not say why.", detail: response.body); return
            }
        }
    }
    private func codeExpired() -> NativeRPCValue { fail("auth-code-expired", "The sign-in code expired before it was entered. Press Connect to get a new one.") }
    private func credential(_ answer: NativeRPCValue, token: String, login: NativeRPCValue, scopes: NativeRPCValue) -> NativeRPCValue {
        func at(_ seconds: Double?) -> NativeRPCValue { seconds.flatMap { $0 > 0 ? .number(now() + $0 * 1000) : nil } ?? .null }
        return BackendGitHubRules.object([("version", .number(1)), ("host", .string(host)), ("token", .string(token)), ("login", login), ("scopes", scopes), ("obtainedAt", .number(now())),
                                          ("expiresAt", at(answer["expires_in"].number)), ("refreshToken", BackendGitHubRules.text(answer["refresh_token"].string)),
                                          ("refreshExpiresAt", at(answer["refresh_token_expires_in"].number)), ("clientKind", .string("github-app"))])
    }
    static let renewAhead: Double = 5 * 60_000
    /// One renewal at a time: GitHub retires a refresh token once used, so a second, overlapping renewal would be refused.
    private func renew() async -> Renewal {
        if let renewal { return await renewal.value }
        let before = readStored()?["token"].string
        let task = Task { await self.renewNow() }
        renewal = task
        let result = await task.value
        renewal = nil
        // Told only once the renewal is over, so a listener that asks for the status cannot wait on itself.
        if case .renewed(let fresh) = result, fresh != before { await changed() }
        return result
    }
    private func renewNow() async -> Renewal {
        guard let stored = readStored(), let token = stored["token"].string else { return .refused }
        if let expiry = stored["expiresAt"].number, now() < expiry - Self.renewAhead { return .renewed(token) } // Renewed meanwhile.
        guard let clientID, let refresh = stored["refreshToken"].string, !refresh.isEmpty, now() < (stored["refreshExpiresAt"].number ?? .infinity) else { return .refused }
        let response: BackendGitHubHTTPResponse
        do { response = try await http.fetch(url: "https://\(host)/login/oauth/access_token", method: "POST", headers: Self.formHeaders, body: Self.form([("client_id", clientID), ("grant_type", "refresh_token"), ("refresh_token", refresh)]), timeoutMilliseconds: 15_000) }
        catch { return .failed(BackendGitHubRepositories.timedOut(error) ? fail("timeout", "GitHub did not answer in time.") : fail("network-down", "Could not reach \(host) — check your connection.", detail: error.localizedDescription)) }
        let parsed = try? NativeRPCValue.parseJSON(Data(response.body.utf8))
        guard response.ok, let fresh = parsed?["access_token"].string, !fresh.isEmpty else {
            // GitHub refuses a spent or expired refresh token with an error such as bad_refresh_token; anything else is worth another try.
            if parsed?["error"].string != nil || (400..<500).contains(response.status) { return .refused }
            return .failed(fail("error", "GitHub answered HTTP \(response.status) when asked to renew the sign-in.", detail: response.body))
        }
        do { try await writeStored(credential(parsed ?? .null, token: fresh, login: stored["login"], scopes: stored["scopes"]), notify: false) }
        catch { return .failed(fail("error", "GitHub renewed the sign-in, but this Mac would not store it safely.", detail: error.localizedDescription, token: fresh)) }
        return .renewed(fresh)
    }
    public func awaitConnect(cwd: String? = nil) async -> NativeRPCValue { if let flow { await flow.task.value }; return await status(cwd: cwd, refresh: true, foldFlowFailure: true) }
    public func cancelConnect(cwd: String? = nil) async -> NativeRPCValue { flow?.task.cancel(); flow = nil; return await status(cwd: cwd, refresh: true, foldFlowFailure: true) }
    /// Lifecycle stop cancels only in-memory work and never signs the user out.
    public func shutdown() { flow?.task.cancel(); flow = nil; generation += 1; cached = nil; accessCache = nil }
    public func flowFailure() -> NativeRPCValue? { lastFlowFailure }
    public func disconnect(cwd: String? = nil) async -> NativeRPCValue {
        let before = await status(refresh: true)
        if before["source"].string == "device-flow" {
            do { try await clearStored() }
            catch { return (await status(cwd: cwd, refresh: true)).setting("failure", fail("error", "The stored GitHub sign-in could not be deleted.", detail: error.localizedDescription)) }
        } else if before["source"].string == "gh-cli" {
            var args = ["auth", "logout", "--hostname", host]
            if let login = before["identity"]["login"].string { args += ["--user", login] }
            do {
                let result = try await gh(args)
                guard result.ok else { throw NativeRPCError(code: "gh", message: result.stderr + "\n" + result.stdout) }
            } catch { return (await status(cwd: cwd, refresh: true)).setting("failure", fail("error", "The GitHub CLI would not sign out. Run gh auth logout in a terminal to finish it.", detail: error.localizedDescription, action: "gh auth logout")) }
        }
        generation += 1; cached = nil; accessCache = nil; lastFlowFailure = nil
        if before["source"].string != "device-flow" { await changed() }
        return await status(cwd: cwd, refresh: true)
    }
}

extension BackendGitHubAuthenticator {
    /// Installs owner dependencies only. The enabled account attachment supplies its existing
    /// lifetime and delete policy; neither this call nor source construction reads credentials.
    public func arrivalConfigureSource(lifetime: CloudArrivalWriteLifetime, stateRoot: URL,
        requireWriter: @escaping @Sendable () throws -> Void,
        deleteGate: @escaping @Sendable () async -> Bool,
        serviceClock: @escaping @Sendable () async -> Int64?) async throws {
        try lifetime.check()
        let expected = file.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("project-secret-files", isDirectory: true).standardizedFileURL
        guard stateRoot.isFileURL, stateRoot.standardizedFileURL.path == expected.path,
            !preparingArrivalSource else { throw CloudFailure.unavailable }
        if let current = arrivalConfiguration {
            if current.lifetime === lifetime { return }
            guard !current.lifetime.isActive else { throw CloudFailure.idReused }
        }
        preparingArrivalSource = true
        defer { preparingArrivalSource = false }
        // A previous account's keeper never receives the new account's key.
        if let old = arrivalKeeper { await old.use(keys: nil) }
        try lifetime.check()
        arrivalKeeper = nil
        arrivalConfiguration = .init(lifetime: lifetime, stateRoot: stateRoot,
            requireWriter: requireWriter, deleteGate: deleteGate, serviceClock: serviceClock)
    }

    public func arrivalLogicalSource(lifetime: CloudArrivalWriteLifetime, released: Bool = false) async throws -> any CloudSecretsLogicalStore {
        try lifetime.check()
        guard let configuration = arrivalConfiguration, configuration.lifetime === lifetime,
            !preparingArrivalSource else { throw CloudFailure.unavailable }
        if let arrivalKeeper { return arrivalKeeper }
        preparingArrivalSource = true
        defer { preparingArrivalSource = false }
        let store = BackendArrivalGitHubLogicalStore(owner: self, lifetime: lifetime, released: released)
        let keeper = BackendProjectSecretFilesSavedDeleteOwner(store: store, stateRoot: configuration.stateRoot,
            gate: configuration.deleteGate, name: { _ in "GitHub sign-in" },
            remove: { try await store.remove($0) }, serviceClock: configuration.serviceClock)
        try await keeper.arrivalBind(lifetime)
        try lifetime.check()
        arrivalKeeper = keeper
        return keeper
    }

    /// The app's known GitHub App flow uses a single-use refresh token. Expiry or an
    /// unfamiliar provider field alone is not proof of that exception (U02).
    nonisolated static func arrivalPortable(_ credential: NativeRPCValue) -> Bool {
        !(credential["clientKind"].string == "github-app"
            && credential["refreshToken"].string?.isEmpty == false
            && credential["expiresAt"].number.map { $0.isFinite && $0 > 0 } == true)
    }

    private func arrivalOwnerMutation<T>(lifetime: CloudArrivalWriteLifetime, _ operation: () throws -> T) throws -> T {
        guard let configuration = arrivalConfiguration, configuration.lifetime === lifetime else { throw CloudFailure.versionChanged }
        if let authority = BackendArrivalW3Keys.mutationAuthority {
            guard authority.account === lifetime else { throw CloudFailure.versionChanged }
        }
        if let lease = BackendArrivalW3Keys.keeperLease {
            guard lease.account === lifetime else { throw CloudFailure.versionChanged }
        }
        if let current = CloudArrivalWriteLifetime.current {
            guard current === lifetime else { throw CloudFailure.versionChanged }
        }
        return try BackendArrivalW3Keys.$additionalOwnerFences.withValue(BackendArrivalW3Keys.additionalOwnerFences + [lifetime]) {
            try BackendArrivalW3Keys.withCurrentOwnerMutation {
                try configuration.requireWriter()
                return try operation()
            }
        }
    }

    fileprivate func arrivalCredential(lifetime: CloudArrivalWriteLifetime) throws -> NativeRPCValue? {
        try lifetime.check()
        guard arrivalConfiguration?.lifetime === lifetime else { throw CloudFailure.versionChanged }
        return try readArrivalCredential()
    }
    private func readArrivalCredential() throws -> NativeRPCValue? {
        do {
            var root = stat(), directory = stat()
            let dataRoot = file.deletingLastPathComponent().deletingLastPathComponent()
            guard lstat(dataRoot.path, &root) == 0, root.st_mode & S_IFMT == S_IFDIR else { throw CloudFailure.unavailable }
            if lstat(file.deletingLastPathComponent().path, &directory) == 0 {
                guard directory.st_mode & S_IFMT == S_IFDIR else { throw CloudFailure.unavailable }
            } else { guard errno == ENOENT else { throw CloudFailure.unavailable } }
            return try cloudSavedCredential()
        }
        catch { throw CloudFailure.unavailable }
    }
    fileprivate func arrivalHasCredential(lifetime: CloudArrivalWriteLifetime) throws -> Bool {
        _ = try arrivalCredential(lifetime: lifetime)
        return try cloudHasLocalCredential()
    }

    fileprivate func arrivalMergeCredential(_ incoming: NativeRPCValue,
        lifetime: CloudArrivalWriteLifetime) async throws -> CloudApplyStatus {
        try Self.cloudValidate(incoming, host: host)
        guard Self.arrivalPortable(incoming) else { throw CloudFailure.invalidRequest }
        let outcome: CloudApplyStatus = try arrivalOwnerMutation(lifetime: lifetime) {
            guard flow == nil, renewal == nil else { throw CloudFailure.unavailable }
            if envToken() != nil { return .keptBoth }
            if let local = try readArrivalCredential() {
                return try sameCredential(local, incoming) ? .alreadyPresent : .keptBoth
            }
            try commitStored(incoming)
            return .applied
        }
        if outcome == .applied { await changed() }
        return outcome
    }

    fileprivate func arrivalRemoveCredential(_ expected: NativeRPCValue, lifetime: CloudArrivalWriteLifetime) async throws -> Bool {
        let removed = try arrivalOwnerMutation(lifetime: lifetime) {
            guard flow == nil, renewal == nil else { throw CloudFailure.unavailable }
            guard let local = try readArrivalCredential() else { return false }
            guard try sameCredential(local, expected) else { return false }
            try commitClearStored()
            return true
        }
        if removed { await changed() }
        return removed
    }
}

/// A format adapter over the retained authenticator; the existing encrypted saved-secret
/// keeper owns original identities, imported receipts, marks and versions.
private struct BackendArrivalGitHubLogicalStore: CloudSecretsLogicalStore {
    let owner: BackendGitHubAuthenticator
    let lifetime: CloudArrivalWriteLifetime
    let released: Bool
    let sourceId = "github"
    let inventoryRow = "I13"
    let domain = CloudSecretsDomain.app

    private func value(_ record: CloudSecretRecord) throws -> NativeRPCValue {
        let value = try BackendCloudSecretsRecords.decode(BackendCloudSecretsGitHubValue.self,
            record, source: sourceId, domain: domain)
        guard value.host == owner.host, record.recordId == "github:" + owner.host else { throw CloudFailure.invalidRequest }
        try BackendGitHubAuthenticator.cloudValidate(value.credential.raw, host: owner.host)
        guard BackendGitHubAuthenticator.arrivalPortable(value.credential.raw) else { throw CloudFailure.invalidRequest }
        return value.credential.raw
    }
    func capture() async throws -> [CloudSecretRecord] {
        guard let credential = try await owner.arrivalCredential(lifetime: lifetime) else { return [] }
        guard BackendGitHubAuthenticator.arrivalPortable(credential) else {
            // A known device-bound sign-in uses the existing Connect flow on the new Mac.
            // It cannot prevent unrelated released app credentials joining their shared domain.
            if released { return [] }
            throw CloudFailure.unavailable
        }
        return [try BackendCloudSecretsRecords.record(sourceId, "github:" + owner.host, domain,
            BackendCloudSecretsGitHubValue(host: owner.host, credential: .init(credential)))]
    }
    func validate(_ record: CloudSecretRecord) async throws { try lifetime.check(); _ = try value(record) }
    func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
        try await owner.arrivalMergeCredential(value(record), lifetime: lifetime)
    }
    func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
        let expected = try value(record)
        if outcome == .keptBoth { return try await owner.arrivalHasCredential(lifetime: lifetime) }
        guard let local = try await owner.arrivalCredential(lifetime: lifetime) else { return false }
        return try CloudSecretsCanonical.encode(CloudValue(local)) == CloudSecretsCanonical.encode(CloudValue(expected))
    }
    func remove(_ record: CloudSecretRecord) async throws -> Bool {
        try await owner.arrivalRemoveCredential(value(record), lifetime: lifetime)
    }
}
