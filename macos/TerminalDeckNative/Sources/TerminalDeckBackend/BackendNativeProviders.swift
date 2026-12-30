import Foundation
import Darwin
import TerminalDeckNativeCore

/// Source provider/catalog semantics for macOS. The GUI login PATH is measured
/// only on demand, successful answers are cached, and failed fallback answers
/// never poison Retry. No process is launched when this adapter is constructed.
public actor BackendNativeProviders: BackendProviderLaunchResolver {
    public nonisolated let readiness: BackendLaunchReadiness = .ready
    private let store: NativeStateStore
    private let dataRoot: URL
    private let environment: [String: String]
    private let home: String
    private let runner: BackendCommandRunner
    private let binaryProbeOverride: (@Sendable (String, [String: String]) async -> (ok: Bool, line: String?))?
    var arrivalMetadataOwners: (id: UUID, generation: UUID, owners: BackendArrivalResolvedLaunch.Owners)?
    private var cachedSessionEnvironment: [String: String]?
    private var cachedPath: String?
    private struct PathAnswer: Sendable { let path: String; let measured: Bool }
    private var probingPath: Task<PathAnswer, Never>?
    private var binaryCache: [String: Binary] = [:]
    /// S1i: a process-free login PATH (tests only); production leaves it nil and measures the login shell.
    private let loginPathOverride: (@Sendable () async throws -> String)?

    public struct Binary: Sendable {
        public let id: String
        public let onPath: String?
        public let runnable: String?
        public let version: String?
        public let broken: Bool
        public let said: String?
        public let usedAlternate: Bool
        public let checkedAt: Date
    }

    public init(store: NativeStateStore, dataRoot: URL, inheritedEnvironment: [String: String], home: String,
                runner: BackendCommandRunner, loginPath loginPathOverride: (@Sendable () async throws -> String)? = nil,
                binaryProbe: (@Sendable (String, [String: String]) async -> (ok: Bool, line: String?))? = nil) throws {
        guard dataRoot.isFileURL, dataRoot.path.hasPrefix("/"), home.hasPrefix("/"),
              !home.contains("\0") else { throw BackendSessionFailure.invalidInput("Provider resolution needs the app's own data root and absolute user home.") }
        self.store = store; self.dataRoot = dataRoot.standardizedFileURL
        environment = BackendSessionEnvironment.stripInherited(inheritedEnvironment)
        self.home = home; self.runner = runner; self.loginPathOverride = loginPathOverride
        binaryProbeOverride = binaryProbe
    }

    public func resetCaches() {
        cachedPath = nil; cachedSessionEnvironment = nil; probingPath = nil; binaryCache.removeAll()
    }

    /// What is spawned to ask for the person's real PATH (lookup.ts `loginPathSpec`, macOS half): their login
    /// shell, or zsh when the environment names none. The marker form keeps a shell greeting from passing as PATH.
    static func loginPathSpec(environment: [String: String]) -> (command: String, arguments: [String]) {
        let shell = environment["SHELL"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
        return (shell, ["-lic", #"printf '\000%s\000' "$PATH""#])
    }

    /// Read only the requested presentation settings, never the full shell environment.
    /// Scrubbing before startup lets .zshrc/.zprofile exports express the person's choice.
    static func loginSessionEnvironmentSpec(environment: [String: String]) -> (command: String, arguments: [String]) {
        let shell = environment["SHELL"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
        let lines = BackendSessionEnvironment.loginShellSettings.sorted().map { name in
            "if [ \"${" + name + "+x}\" = x ]; then printf '\\000%s\\000%s' '" + name + "' \"$" + name + "\"; fi"
        }
        return (shell, ["-lic", lines.joined(separator: "\n") + "; printf '\\000' END"])
    }

    static func parseLoginSessionEnvironment(_ output: String) -> [String: String] {
        let parts = output.components(separatedBy: "\0")
        var settings: [String: String] = [:]
        var index = 1 // Ignore any shell greeting before the first marker.
        while index + 1 < parts.count {
            let name = parts[index], value = parts[index + 1]
            guard BackendSessionEnvironment.loginShellSettings.contains(name) else { return [:] }
            settings[name] = value; index += 2
        }
        return settings
    }

    public func loginSessionEnvironment() async -> [String: String] {
        if let cachedSessionEnvironment { return cachedSessionEnvironment }
        let clean = BackendSessionEnvironment.stripLauncher(environment)
        let spec = Self.loginSessionEnvironmentSpec(environment: clean)
        do {
            let result = try await runner.run(command: spec.command, arguments: spec.arguments,
                environment: clean, cwd: home, timeoutMilliseconds: 5_000)
            guard result.succeeded else { return [:] }
            let settings = Self.parseLoginSessionEnvironment(result.output)
            cachedSessionEnvironment = settings
            return settings
        } catch { return [:] } // Failure never restores the launcher's settings.
    }

    public func loginPath() async throws -> String {
        if let loginPathOverride { return withAppToolsFolders(try await loginPathOverride()) }
        if let cachedPath { return withAppToolsFolders(cachedPath) }
        if let probingPath { return withAppToolsFolders(Self.withOfficialInstallFolder(await probingPath.value.path, home: home)) }
        let spec = Self.loginPathSpec(environment: environment)
        let env = environment, runner = runner, home = home
        let fallback = env["PATH"] ?? ""
        // A fixed marker prevents a .zshrc greeting from being mistaken for
        // PATH. No untrusted name or value is interpolated into shell source.
        let task = Task<PathAnswer, Never> {
            do {
                let answer = try await runner.run(command: spec.command,
                    arguments: spec.arguments, environment: env,
                    cwd: home, timeoutMilliseconds: 5_000)
                guard answer.succeeded else { return PathAnswer(path: fallback, measured: false) }
                let parts = answer.output.components(separatedBy: "\0")
                guard parts.count >= 3, !parts[1].isEmpty, !parts[1].contains(where: { $0.isNewline }) else { return PathAnswer(path: fallback, measured: false) }
                return PathAnswer(path: parts[1], measured: true)
            } catch { return PathAnswer(path: fallback, measured: false) }
        }
        probingPath = task
        let raw = await task.value
        let answer = PathAnswer(path: Self.withOfficialInstallFolder(raw.path, home: home), measured: raw.measured)
        probingPath = nil
        if answer.measured { cachedPath = answer.path }
        return withAppToolsFolders(answer.path)
    }

    /// CONNECT-SKILLS (11 Oct): Claude Code's and Codex's official installers put the AI in ~/.local/bin, and
    /// Claude's does not add that folder to PATH. A stranger who pressed Install must not then hear "not
    /// installed", so the folder is always looked in, after everything already on their PATH.
    public nonisolated static func withOfficialInstallFolder(_ path: String, home: String) -> String {
        let folder = URL(fileURLWithPath: home).appendingPathComponent(".local/bin").path
        let parts = path.split(separator: ":").map(String.init)
        guard home.hasPrefix("/"), !parts.contains(folder), !parts.contains(folder + "/") else { return path }
        return (parts + [folder]).joined(separator: ":")
    }

    /// App installs have a physical executable, not a link in a global bin directory.
    /// Add only installed folders so an empty app root preserves the legacy PATH.
    private func withAppToolsFolders(_ path: String) -> String {
        var parts = path.components(separatedBy: ":")
        for id in ["claude", "codex", "gemini", "gh", "node"] {
            guard let executable = appOwnedExecutable(id), Self.lookup(executable, path: "") != nil else { continue }
            let folder = URL(fileURLWithPath: executable).deletingLastPathComponent().path
            if !parts.contains(where: { $0 == folder || $0 == folder + "/" }) { parts.append(folder) }
        }
        // The portable packages carry Node/npm/npx. Child tools use those same verified
        // local runtimes; a clean sign-in never needs the old machine's Node installation.
        for id in ["node", "gemini"] {
            guard let installed = appOwnedExecutable(id), Self.lookup(installed, path: "") != nil else { continue }
            let runtime = URL(fileURLWithPath: installed).resolvingSymlinksInPath().deletingLastPathComponent()
                .appendingPathComponent("runtime/bin", isDirectory: true)
            if Self.lookup(runtime.appendingPathComponent("node").path, path: "") != nil,
                !parts.contains(runtime.path) { parts.append(runtime.path) }
        }
        return parts.joined(separator: ":")
    }

    private func appOwnedExecutable(_ id: String) -> String? {
        guard ["claude", "codex", "gemini", "gh", "node"].contains(id) else { return nil }
        return dataRoot.appendingPathComponent("tools", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true).appendingPathComponent(id).path
    }

    public func resolve(_ input: BackendCreateSessionInput, loginPath: String) async throws -> BackendProviderSpec {
        if let resolved = BackendArrivalResolvedLaunch.current {
            try resolved.requireResolver(self)
            try resolved.requireInput(input)
            try await resolved.revalidate()
            let provider = try await runnable(resolved.providerMetadata(), path: loginPath, refresh: true)
            try await resolved.revalidate()
            return provider
        }
        let preferences = await store.getPreferences()
        let requested = input.provider ?? preferences["defaultProvider"].string ?? "claude"
        if requested == "shell" {
            let shell = environment["SHELL"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
            guard Self.lookup(shell, path: loginPath) != nil else {
                throw BackendSessionFailure.unsupported("The configured login shell is not executable.")
            }
            if let line = input.commandLine?.line {
                let launch = BackendCommandLine.launch(shell: shell, line: line, path: loginPath)
                return BackendProviderSpec(id: "shell", command: launch.command, args: launch.arguments, resumeArgs: [])
            }
            // AGT: a restored shell tab whose AI was running resumes it, then stays the same login shell.
            let agent = input.shellAgent.map { AGTShellAgent(provider: $0.provider, conversationID: $0.conversationId, cwd: $0.cwd, updatedAt: 0) }
            return BackendProviderSpec(id: "shell", command: shell, args: AGTShellAgents.shellArguments(shell: shell, agent: agent), resumeArgs: [])
        }
        if requested.hasPrefix("custom:") {
            // 18 Oct (#112): the same reader and limits as Settings (any number of agents, 4 MB), not a stricter copy.
            let agents = BackendCustomAgentsRules.read(dataRoot.appendingPathComponent(BackendCustomAgentsRules.fileName))
            guard let custom = agents.first(where: { $0["id"].string == requested }),
                  let command = Self.lookup(custom["command"].string ?? "", path: loginPath) else {
                throw BackendSessionFailure.unsupported("\(requested) could not be found on this machine, so it was not started. No substitute shell was started.")
            }
            return BackendProviderSpec(id: requested, command: command, args: (custom["args"].elements ?? []).compactMap(\.string),
                resumeArgs: (custom["resumeArgs"].elements ?? []).compactMap(\.string))
        }
        guard ["claude", "codex", "gemini"].contains(requested) else { throw BackendSessionFailure.providerMismatch }
        let binary = await resolveBinary(requested, path: loginPath)
        guard let command = binary.runnable else {
            throw BackendSessionFailure.unsupported(binary.broken
                ? "\(requested) is installed but its launcher will not run. Repair that CLI or choose another agent."
                : "\(requested) could not be found on the login shell's PATH. Install it or choose another agent.")
        }
        let arguments = requested == "codex" ? BackendAgentStartup.codexArguments : []
        return BackendProviderSpec(id: requested, command: command, args: arguments,
            resumeArgs: requested == "claude" ? ["--continue"] : requested == "codex" ? arguments + ["resume", "--last"] : [])
    }

    /// Selection metadata deliberately has no executable precondition. Only resolve()
    /// may turn it into a runnable provider, after the caller's readiness barrier.
    func arrivalProviderMetadata(_ input: BackendCreateSessionInput) async throws -> BackendProviderSpec {
        let preferences = await store.getPreferences()
        let requested = input.provider ?? input.agentSettings?.provider ?? preferences["defaultProvider"].string ?? "claude"
        if let settings = input.agentSettings, settings.provider != requested { throw BackendSessionFailure.providerMismatch }
        if requested == "shell" {
            let shell = environment["SHELL"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/bin/zsh"
            return .init(id: requested, command: shell, args: ["-l"], resumeArgs: [])
        }
        if requested.hasPrefix("custom:") {
            let agents = BackendCustomAgentsRules.read(dataRoot.appendingPathComponent(BackendCustomAgentsRules.fileName))
            guard let custom = agents.first(where: { $0["id"].string == requested }),
                let command = custom["command"].string, !command.isEmpty else { throw BackendSessionFailure.providerMismatch }
            return .init(id: requested, command: command, args: (custom["args"].elements ?? []).compactMap(\.string),
                resumeArgs: (custom["resumeArgs"].elements ?? []).compactMap(\.string))
        }
        guard ["claude", "codex", "gemini"].contains(requested) else { throw BackendSessionFailure.providerMismatch }
        let arguments = requested == "codex" ? BackendAgentStartup.codexArguments : []
        return .init(id: requested, command: requested, args: arguments,
            resumeArgs: requested == "claude" ? ["--continue"] : requested == "codex" ? arguments + ["resume", "--last"] : [])
    }

    private func runnable(_ metadata: BackendProviderSpec, path: String, refresh: Bool) async throws -> BackendProviderSpec {
        let command: String
        if ["claude", "codex", "gemini"].contains(metadata.id) {
            let binary = await resolveBinary(metadata.id, path: path, refresh: refresh)
            guard let found = binary.runnable else { throw BackendSessionFailure.unsupported("The selected agent is not runnable on this computer.") }
            command = found
        } else {
            guard let found = Self.lookup(metadata.command, path: path) else { throw BackendSessionFailure.providerMismatch }
            command = found
        }
        return .init(id: metadata.id, command: command, args: metadata.args, resumeArgs: metadata.resumeArgs)
    }

    public func resolveBinary(_ id: String, path: String, refresh: Bool = false) async -> Binary {
        // A newly arrived app executable must not stay hidden by a cached miss.
        let appOwned = appOwnedExecutable(id).flatMap { Self.lookup($0, path: "") }
        let key = id + ":" + path + ":" + (appOwned ?? "")
        let now = Date()
        if !refresh, let cached = binaryCache[key], now.timeIntervalSince(cached.checkedAt) < 20 { return cached }
        let onPath = ["claude", "codex", "gemini", "gh", "node"].contains(id) ? Self.lookup(id, path: path) : nil
        var env = environment
        env["PATH"] = path
        var said: String?
        if let onPath {
            let probe = await versionProbe(onPath, environment: env)
            if probe.ok {
                // C60/D05: Gemini's Upgrade puts the new copy in ~/.local/bin (Homebrew disabled its formula). An older
                // Homebrew or PATH copy found first must not keep running: the newer official copy is the one used.
                let official = URL(fileURLWithPath: home).appendingPathComponent(".local/bin/gemini").path
                if id == "gemini", official != onPath, Self.lookup(official, path: "") != nil {
                    let fresh = await versionProbe(official, environment: env)
                    if fresh.ok, Self.isNewer(fresh.line, than: probe.line) {
                        let result = Binary(id: id, onPath: onPath, runnable: official, version: fresh.line,
                            broken: false, said: nil, usedAlternate: true, checkedAt: now)
                        binaryCache[key] = result
                        return result
                    }
                }
                let result = Binary(id: id, onPath: onPath, runnable: onPath, version: probe.line,
                    broken: false, said: nil, usedAlternate: false, checkedAt: now)
                binaryCache[key] = result
                return result
            }
            said = probe.line
        }
        // A broken copy earlier on PATH hides the fresh one the app's Install put in the official folder.
        let official = URL(fileURLWithPath: home).appendingPathComponent(".local/bin/" + id).path
        var alternates = [official] + (appOwned.map { [$0] } ?? [])
        if id == "codex" { alternates.append(URL(fileURLWithPath: home).appendingPathComponent(".codex/plugins/.plugin-appserver/codex").path) }
        for alternate in alternates where ["claude", "codex", "gemini"].contains(id) && alternate != onPath {
            if Self.lookup(alternate, path: path) != nil {
                let probe = await versionProbe(alternate, environment: env)
                if probe.ok {
                    // "Used instead of the one on your PATH" only when there is one on the PATH.
                    let result = Binary(id: id, onPath: onPath, runnable: alternate, version: probe.line,
                        broken: false, said: said, usedAlternate: alternate != official || onPath != nil, checkedAt: now)
                    binaryCache[key] = result
                    return result
                }
            }
        }
        let result = Binary(id: id, onPath: onPath, runnable: nil, version: nil,
            broken: onPath != nil || appOwned != nil, said: said, usedAlternate: false, checkedAt: now)
        binaryCache[key] = result
        return result
    }

    private func versionProbe(_ command: String, environment: [String: String]) async -> (ok: Bool, line: String?) {
        if let binaryProbeOverride { return await binaryProbeOverride(command, environment) }
        do {
            let result = try await runner.run(command: command, arguments: ["--version"], environment: environment,
                cwd: home, timeoutMilliseconds: 6_000)
            let spawnFailure = result.output.range(of: #"\bENOENT\b"#, options: .regularExpression) != nil &&
                result.output.range(of: #"\bspawn\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            let clean = result.output.replacingOccurrences(of: #"\x1b\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"#, with: "", options: .regularExpression)
            let line = clean.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty && !$0.hasPrefix("at ") }.map { String($0.prefix(200)) }
            return (result.succeeded && !spawnFailure, line)
        } catch { return (false, nil) }
    }

    /// Is the first dotted version number in `line` (for example "0.21.3") higher than the one in `other`? A line with
    /// no version number is never newer.
    nonisolated static func isNewer(_ line: String?, than other: String?) -> Bool {
        func parts(_ text: String?) -> [Int]? {
            guard let text, let range = text.range(of: #"\d+(\.\d+)+"#, options: .regularExpression) else { return nil }
            return text[range].split(separator: ".").map { Int($0) ?? 0 }
        }
        guard let a = parts(line) else { return false }
        guard let b = parts(other) else { return true }
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0, y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    public nonisolated static func lookup(_ command: String, path: String) -> String? {
        guard !command.isEmpty, !command.contains("\0"), !path.contains("\0") else { return nil }
        let candidates = command.hasPrefix("/") ? [command] : path.components(separatedBy: ":")
            .filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0).appendingPathComponent(command).path }
        for candidate in candidates {
            var info = stat()
            if access(candidate, X_OK) == 0, stat(candidate, &info) == 0, info.st_mode & S_IFMT == S_IFREG { return candidate }
        }
        return nil
    }
}
