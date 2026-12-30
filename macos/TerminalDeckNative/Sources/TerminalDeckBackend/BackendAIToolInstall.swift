import Foundation
import Darwin
import CryptoKit
import TerminalDeckNativeCore

// CONNECT-SKILLS (Asad "go", 11 Oct): one-click install of the coding AIs, for strangers. Before this a missing
// Claude Code, Codex or Gemini only showed a terminal command (`npm install -g …`), which also needed Node.js.
// Now an Install button runs the AI's OWN official route, shows where it stands, checks it works, and the screen
// goes on to sign-in. Routes (checked against the vendors' pages on 11 Oct 2026):
//  - Claude Code: Anthropic's native installer, `curl -fsSL https://claude.ai/install.sh | bash`. Needs no Node.js;
//    puts `claude` in ~/.local/bin and does not touch PATH (the app adds ~/.local/bin to its own lookup).
//  - Codex: OpenAI's standalone installer, `curl -fsSL https://chatgpt.com/codex/install.sh | sh` (no Node.js,
//    ~/.local/bin); then Homebrew (`brew install --cask codex`) or npm (`npm install -g @openai/codex`) only if present.
//  - Gemini CLI: npm in the person’s own ~/.local folder. If npm is missing, reuse the verified official
//    Node runtime download used by program arrival; no disabled Homebrew formula or password prompt.
// Never with admin rights: no sudo, no askpass, no terminal to type a password into (stdin is empty), so anything
// that wants the Mac password fails and says so instead of asking silently.

/// What to run for one AI, decided from what this Mac has. Pure: tests read it directly.
public enum BackendAIToolInstallPlan {
    public static let tools = ["claude", "codex", "gemini"]
    public static let claudeScript = "https://claude.ai/install.sh"
    public static let codexScript = "https://chatgpt.com/codex/install.sh"
    public static let nodeDownload = "https://nodejs.org/en/download"
    public static let pages = ["claude": "https://code.claude.com/docs/en/setup", "codex": "https://github.com/openai/codex",
                               "gemini": "https://github.com/google-gemini/gemini-cli"]

    public enum Kind: String, Sendable { case script, homebrew, npm }
    public struct Attempt: Equatable, Sendable {
        public let kind: Kind
        /// Said on screen: "the official installer", "Homebrew", "npm".
        public let label: String
        /// `.script`: the vendor's installer address and the shell that runs it.
        public let scriptURL: String?
        public let shell: String?
        /// `.homebrew` / `.npm`: the resolved program and its arguments.
        public let command: String?
        public let arguments: [String]
        public let environment: [String: String]
        public var argv: [String] { (command ?? shell).map { [$0] + arguments } ?? arguments }
    }
    public enum Plan: Equatable, Sendable {
        case attempts([Attempt])
        /// Nothing on this Mac can install it: what to get, in plain words, and where.
        case needs(message: String, helpURL: String)
    }

    static func script(_ url: String, shell: String, environment: [String: String] = [:]) -> Attempt {
        Attempt(kind: .script, label: "the official installer", scriptURL: url, shell: shell, command: nil, arguments: [], environment: environment)
    }
    static func brew(_ brew: String, _ arguments: [String]) -> Attempt {
        Attempt(kind: .homebrew, label: "Homebrew", scriptURL: nil, shell: nil, command: brew, arguments: arguments,
                environment: ["HOMEBREW_NO_AUTO_UPDATE": "1", "HOMEBREW_NO_ENV_HINTS": "1", "HOMEBREW_NO_INSTALL_CLEANUP": "1", "CI": "1"])
    }
    static func npm(_ npm: String, _ package: String) -> Attempt {
        Attempt(kind: .npm, label: "npm", scriptURL: nil, shell: nil, command: npm, arguments: ["install", "-g", package],
                environment: ["CI": "1", "npm_config_yes": "true", "npm_config_fund": "false", "npm_config_audit": "false"])
    }

    public static func plan(_ tool: String, brew: String?, npm: String?) -> Plan {
        switch tool {
        case "claude":
            return .attempts([script(claudeScript, shell: "/bin/bash")])
        case "codex":
            var attempts = [script(codexScript, shell: "/bin/sh", environment: ["CODEX_NON_INTERACTIVE": "1"])]
            if let brew { attempts.append(Self.brew(brew, ["install", "--cask", "codex"])) }
            if let npm { attempts.append(Self.npm(npm, "@openai/codex")) }
            return .attempts(attempts)
        case "gemini":
            if let npm { return .attempts([Self.npm(npm, "@google/gemini-cli")]) }
            return .needs(message: "Gemini CLI needs Node.js. Terminal Deck downloads its official runtime before installing Gemini.", helpURL: nodeDownload)
        default:
            return .needs(message: "Terminal Deck installs Claude Code, Codex and Gemini CLI. This one is set up by hand.", helpURL: "")
        }
    }

    /// FINAL-CONNECT (row 36): Settings › Coding AI › Updates "Upgrade it" did nothing. An upgrade goes through the route
    /// that put the AI there: Homebrew's copy with Homebrew, npm's with npm, anything else with the vendor's installer.
    public static func upgradePlan(_ tool: String, installedAt runnable: String?, brew: String?, npm: String?) -> Plan {
        let real = runnable.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } ?? ""
        let byBrew = real.contains("/Cellar/") || real.contains("/Caskroom/") || real.hasPrefix("/opt/homebrew/")
        let packages = ["claude": "@anthropic-ai/claude-code", "codex": "@openai/codex", "gemini": "@google/gemini-cli"]
        // Homebrew disabled Gemini's formula on 18 December. Even an old Homebrew copy moves to npm.
        if tool == "gemini" { return plan(tool, brew: nil, npm: npm) }
        if byBrew, let brew {
            let formula: [String] = tool == "gemini" ? ["upgrade", "gemini-cli"] : ["upgrade", "--cask", tool == "claude" ? "claude-code" : "codex"]
            return .attempts([Self.brew(brew, formula)])
        }
        if real.contains("/node_modules/"), let npm, let package = packages[tool] { return .attempts([Self.npm(npm, package + "@latest")]) }
        if tool == "gemini" {
            if let npm { return .attempts([Self.npm(npm, "@google/gemini-cli@latest")]) }
            return .needs(message: "This Gemini CLI was not installed with Homebrew or npm, so Terminal Deck cannot tell how to update it. Update it the way it was installed.", helpURL: pages["gemini"] ?? "")
        }
        return plan(tool, brew: nil, npm: nil)
    }

    /// The installer's environment: the app's own minus anything that could act as another account or ask for an
    /// admin password, with a PATH that always has the system folders. stdin is empty, so nothing can prompt.
    public static func environment(inherited: [String: String], path: String, home: String, extra: [String: String]) -> [String: String] {
        var env = BackendSessionEnvironment.stripInherited(inherited)
        for key in ["SUDO_ASKPASS", "SSH_ASKPASS", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "GEMINI_CLI_HOME"] { env[key] = nil }
        var parts = path.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        for system in ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] where !parts.contains(system) { parts.append(system) }
        env["PATH"] = parts.joined(separator: ":")
        env["HOME"] = home
        env["NONINTERACTIVE"] = "1"
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"
        env.merge(extra) { _, new in new }
        return env
    }

    /// Homebrew outside the login PATH still counts (a fresh Mac's shell may not load it yet).
    public static func findBrew(path: String, lookup: (String, String) -> String?) -> String? {
        lookup("brew", path) ?? ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { lookup($0, path) != nil }
    }
}

/// The person-facing sentence for a missing or broken AI. One wording everywhere (11 Oct: three screens each said
/// "Install it with `npm install -g …`", which a stranger cannot act on and which also needed Node.js).
public enum BackendAIToolInstallText {
    public static let marker = "is not installed on this Mac"
    /// `button`: the screen shows an Install button beside the line.
    public static func missing(_ label: String, button: Bool = true) -> String {
        button ? "\(label) \(marker) yet. Press Install and Terminal Deck sets it up for you."
               : "\(label) \(marker) yet. Settings › Coding AI installs it with one click."
    }
    public static func broken(_ label: String, at path: String?) -> String {
        "\(label) is installed\(path.map { " at \($0)" } ?? "") but will not start. Press Install to put a fresh copy in place."
    }
    /// Which AI a sentence says is missing (so a screen can offer Install beside an error from the sign-in).
    public static func missingTool(in text: String) -> String? {
        guard text.contains(marker) || text.contains("but will not start") else { return nil }
        return BackendAIToolInstallPlan.tools.first { text.hasPrefix(CodingAICatalog.label($0) + " ") }
    }
}

/// Runs one program and hands each output line over as it comes. Tests supply their own.
public protocol BackendAIToolInstallRunning: Sendable {
    func run(_ argv: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int,
             line: @escaping @Sendable (String) -> Void) async -> (ok: Bool, output: String)
}

public struct BackendAIToolInstallProcessRunner: BackendAIToolInstallRunning {
    public init() {}
    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var child: NativeChild?
        private var cancelled = false
        func install(_ value: NativeChild) {
            lock.withLock { child = value; if cancelled { value.endAfter(.milliseconds(1), grace: .seconds(1)) } }
        }
        func cancel() {
            lock.withLock { cancelled = true; child?.endAfter(.milliseconds(1), grace: .seconds(1)) }
        }
    }
    private final class Collector: @unchecked Sendable {
        private let lock = NSLock(); private var pending = Data(); private var tail = ""
        let line: @Sendable (String) -> Void
        init(line: @escaping @Sendable (String) -> Void) { self.line = line }
        func add(_ data: Data) {
            var lines: [String] = []
            lock.withLock {
                pending.append(data)
                while let cut = pending.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                    let text = String(decoding: pending[pending.startIndex..<cut], as: UTF8.self)
                    pending.removeSubrange(pending.startIndex...cut)
                    if !text.trimmingCharacters(in: .whitespaces).isEmpty { lines.append(text) }
                }
                tail = String((tail + String(decoding: data, as: UTF8.self)).suffix(16_384))
            }
            for each in lines { line(BackendAIToolInstaller.clean(each)) }
        }
        var text: String { lock.withLock { tail } }
    }
    public func run(_ argv: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int,
                    line: @escaping @Sendable (String) -> Void) async -> (ok: Bool, output: String) {
        guard let program = argv.first, program.hasPrefix("/"), !(argv + [cwd]).contains(where: { $0.contains("\0") }) else { return (false, "No program to run.") }
        let collector = Collector(line: line)
        let cancellation = Cancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: Self.runBlocking(argv, environment: environment, cwd: cwd,
                        timeoutMilliseconds: timeoutMilliseconds, collector: collector, cancellation: cancellation))
                }
            }
        } onCancel: { cancellation.cancel() }
    }

    /// The standard runner (`NativeChild`): its own process group, output and errors on one pipe, stdin empty,
    /// reaped by its own pid (11 Oct: Foundation's Process.waitUntilExit never returned after a real Claude install
    /// had finished). On timeout the whole group gets SIGTERM, then SIGKILL 5 s later, the installer's own downloads
    /// included; when the installer ends, a helper it left in its group goes too, so nothing holds the pipe open.
    private static func runBlocking(_ argv: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int,
                                    collector: Collector, cancellation: Cancellation) -> (ok: Bool, output: String) {
        let child: NativeChild
        do {
            child = try NativeChild.start(.init(argv[0], Array(argv.dropFirst()), environment: environment, cwd: cwd, errors: .merged),
                                          output: { collector.add($0) })
        } catch { return (false, error.localizedDescription) }   // "<program> could not be started (POSIX status N)."
        child.endAfter(.milliseconds(timeoutMilliseconds), grace: .seconds(5))
        cancellation.install(child)
        let end = child.waitUntilExit()
        var said = end.timedOut ? collector.text + "\n(stopped: it took longer than \(timeoutMilliseconds / 60_000) minutes)" : collector.text
        if !end.timedOut, end.code != 0, said.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            said = "The process exited with status " + String(end.code) + "."
        }
        return (!end.timedOut && end.code == 0, said)
    }
}

/// One install per AI at a time; where each stands, for the screens (event `ai-tools:install-progress`) and for
/// the AIs (tools ai_tools_install / ai_tools_status).
public actor BackendAIToolInstaller {
    public static let progressEvent = "ai-tools:install-progress"
    public static let channels = ["ai-tools:install", "ai-tools:install-state"]

    public struct Status: Equatable, Sendable {
        /// idle | running | installed | failed | needs
        public var state: String = "idle"
        public var tool: String
        /// What it is doing now, in plain words.
        public var step: String = ""
        /// The installer's last line of output (shown small, for the curious).
        public var line: String = ""
        public var message: String = ""
        public var route: String?
        public var version: String?
        public var helpURL: String?
        public var startedAt: Double?
        public var finishedAt: Double?
        public init(tool: String) { self.tool = tool }
        public var label: String { CodingAICatalog.label(tool) }
        public var wire: NativeRPCValue {
            func text(_ value: String?) -> NativeRPCValue { value.map(NativeRPCValue.string) ?? .null }
            return .object([.init("tool", .string(tool)), .init("label", .string(label)), .init("state", .string(state)),
                            .init("step", .string(step)), .init("line", .string(line)), .init("message", .string(message)),
                            .init("route", text(route)), .init("version", text(version)), .init("helpURL", text(helpURL)),
                            .init("startedAt", startedAt.map(NativeRPCValue.number) ?? .null),
                            .init("finishedAt", finishedAt.map(NativeRPCValue.number) ?? .null)])
        }
    }

    public struct Dependencies: Sendable {
        public let runner: any BackendAIToolInstallRunning
        public let loginPath: @Sendable () async throws -> String
        public let lookup: @Sendable (String, String) -> String?
        /// (tool, refresh) → the runnable program and its version line, as session launch would find it.
        public let installed: @Sendable (String, Bool) async -> (runnable: String?, version: String?)
        public let resetCaches: @Sendable () async -> Void
        public let publish: @Sendable (NativeRPCValue) async -> Void
        /// Where installer scripts are downloaded (inside the app's data folder), removed after each run.
        public let scratch: URL
        public let home: String
        public let environment: [String: String]
        public let now: @Sendable () -> Double
        public let prepareNode: @Sendable (URL) async throws -> String
        public init(runner: any BackendAIToolInstallRunning = BackendAIToolInstallProcessRunner(),
                    loginPath: @escaping @Sendable () async throws -> String,
                    lookup: @escaping @Sendable (String, String) -> String? = { BackendNativeProviders.lookup($0, path: $1) },
                    installed: @escaping @Sendable (String, Bool) async -> (runnable: String?, version: String?),
                    resetCaches: @escaping @Sendable () async -> Void, publish: @escaping @Sendable (NativeRPCValue) async -> Void,
                    scratch: URL, home: String, environment: [String: String],
                    now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 * 1000 },
                    prepareNode: @escaping @Sendable (URL) async throws -> String = BackendAIToolInstaller.prepareGeminiNode) {
            self.runner = runner; self.loginPath = loginPath; self.lookup = lookup; self.installed = installed
            self.resetCaches = resetCaches; self.publish = publish; self.scratch = scratch; self.home = home
            self.environment = environment; self.now = now; self.prepareNode = prepareNode
        }
    }

    public static let downloadTimeout = 120_000, installTimeout = 900_000
    private let dependencies: Dependencies
    private var statuses: [String: Status] = [:]
    private var jobs: [String: Task<Status, Never>] = [:]
    private var lastLineSent: [String: Double] = [:]
    private var arrivalPackages: [String: ArrivalResolved] = [:]
    private var arrivalStages: [String: ArrivalStage] = [:]
    private var arrivalBusy: Set<String> = []
    private var arrivalBindings: [UUID: ArrivalBinding] = [:]
    private var arrivalResolutions: [String: ArrivalResolutionJob] = [:]
    private var arrivalApprovals: [UUID: ArrivalApproval] = [:]
    private var arrivalDrains: [UUID: ArrivalDrain] = [:]
    private var arrivalObservers: [UUID: ArrivalObserver] = [:]
    public init(dependencies: Dependencies) { self.dependencies = dependencies }

    static func clean(_ raw: String) -> String {
        let plain = raw.replacingOccurrences(of: #"\x1b\[[0-9;?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(plain.prefix(240))
    }

    private static func require(_ tool: String) throws {
        guard BackendAIToolInstallPlan.tools.contains(tool) else {
            throw NativeRPCError.invalidArguments("Terminal Deck installs claude, codex or gemini.")
        }
    }

    public func status(_ tool: String) throws -> Status {
        try Self.require(tool)
        return statuses[tool] ?? Status(tool: tool)
    }
    public func all() -> [Status] { (BackendAIToolInstallPlan.tools + statuses.keys.filter { !BackendAIToolInstallPlan.tools.contains($0) }.sorted()).map { statuses[$0] ?? Status(tool: $0) } }

    /// Starts the install (or joins the one running) and answers at once. `upgrade`: also when it is already there.
    public func start(_ tool: String, upgrade: Bool = false) throws -> Status {
        try Self.require(tool)
        if jobs[tool] != nil, let running = statuses[tool] { return running }
        guard !arrivalBusy.contains(where: { URL(fileURLWithPath: $0).lastPathComponent == tool }) else {
            throw ArrivalFailure.busy
        }
        var status = Status(tool: tool)
        status.state = "running"; status.step = "Checking this Mac"; status.startedAt = dependencies.now()
        statuses[tool] = status
        jobs[tool] = Task { [weak self] in
            guard let self else { return Status(tool: tool) }
            let finished = await self.perform(tool, upgrade: upgrade)
            await self.done(tool)
            return finished
        }
        return status
    }

    /// Starts (or joins) and waits for the end. For the AI tools.
    public func install(_ tool: String, upgrade: Bool = false) async throws -> Status {
        _ = try start(tool, upgrade: upgrade)
        guard let job = jobs[tool] else { return try status(tool) }
        return await job.value
    }

    private func done(_ tool: String) { jobs[tool] = nil }

    private func update(_ tool: String, publish: Bool = true, _ change: (inout Status) -> Void) async {
        var status = statuses[tool] ?? Status(tool: tool)
        change(&status)
        statuses[tool] = status
        if publish { await dependencies.publish(status.wire) }
    }

    private func heard(_ tool: String, _ line: String) async {
        guard !line.isEmpty, statuses[tool]?.state == "running" else { return }
        // Lines come fast from a package manager: the screen gets at most two a second.
        let now = dependencies.now(), send = now - (lastLineSent[tool] ?? 0) >= 500
        if send { lastLineSent[tool] = now }
        await update(tool, publish: send) { $0.line = line }
    }

    private func finish(_ tool: String, state: String, message: String, version: String? = nil, helpURL: String? = nil) async -> Status {
        await update(tool) {
            $0.state = state; $0.message = message; $0.version = version; $0.helpURL = helpURL
            $0.step = state == "installed" ? "Installed" : state == "needs" ? "Needs something first" : "Stopped"
            $0.finishedAt = dependencies.now()
        }
        for observer in arrivalObservers.values { observer.continuation.yield(.sourceChanged("ai-programs")) }
        return statuses[tool] ?? Status(tool: tool)
    }

    private func perform(_ tool: String, upgrade: Bool = false) async -> Status {
        let label = CodingAICatalog.label(tool)
        await update(tool) { _ in }
        let before = await dependencies.installed(tool, true)
        if before.runnable != nil, !upgrade {
            return await finish(tool, state: "installed", message: "\(label) is already installed\(before.version.map { " (\($0))" } ?? "").", version: before.version)
        }
        var path: String
        do { path = try await dependencies.loginPath() } catch { path = dependencies.environment["PATH"] ?? "/usr/bin:/bin" }
        let lookup = dependencies.lookup
        let brew = BackendAIToolInstallPlan.findBrew(path: path, lookup: lookup)
        var npm = lookup("npm", path)
        var privateNode = tool == "gemini" ? lookup("node", path) : nil
        if tool == "gemini", npm == nil {
            await update(tool) { $0.step = "Setting up Node.js for Gemini CLI" }
            do {
                let root = URL(fileURLWithPath: dependencies.home).appendingPathComponent(".local/share/terminaldeck/gemini-node")
                let prepared = try await dependencies.prepareNode(root)
                npm = prepared
                let bin = URL(fileURLWithPath: prepared).deletingLastPathComponent()
                privateNode = bin.appendingPathComponent("node").path
            } catch {
                // Keep the safe stage and error code in diagnostics, not the person's install message.
                NSLog("[native ai install] Node.js setup failed: %@", Self.nodeSetupReason(error))
                return await finish(tool, state: "failed", message: "Gemini CLI was not installed: Node.js could not be set up. Press Install again.")
            }
        }
        if tool == "gemini", let npm {
            // npm's launcher uses /usr/bin/env node; keep the matching runtime ahead of other copies.
            path = URL(fileURLWithPath: npm).deletingLastPathComponent().path + ":" + path
        }
        let plan = upgrade && before.runnable != nil ? BackendAIToolInstallPlan.upgradePlan(tool, installedAt: before.runnable, brew: brew, npm: npm)
                                                     : BackendAIToolInstallPlan.plan(tool, brew: brew, npm: npm)
        guard case .attempts(let attempts) = plan else {
            if case .needs(let message, let help) = plan { return await finish(tool, state: "needs", message: message, helpURL: help.isEmpty ? nil : help) }
            return await finish(tool, state: "failed", message: "\(label) cannot be installed from here.")
        }
        var reasons: [String] = []
        for attempt in attempts {
            guard !Task.isCancelled else { break }
            await update(tool) { $0.route = attempt.label; $0.line = "" }
            var env = BackendAIToolInstallPlan.environment(inherited: dependencies.environment, path: path, home: dependencies.home, extra: attempt.environment)
            if tool == "gemini", attempt.kind == .npm {
                env["npm_config_prefix"] = URL(fileURLWithPath: dependencies.home).appendingPathComponent(".local").path
                env["npm_config_cache"] = dependencies.scratch.appendingPathComponent("npm-cache").path
                env["npm_config_userconfig"] = "/dev/null"
                env["npm_config_globalconfig"] = dependencies.scratch.appendingPathComponent("npmrc-global").path
            }
            let result: (ok: Bool, output: String)
            switch attempt.kind {
            case .script:
                result = await runScript(tool, attempt, environment: env)
            case .homebrew, .npm:
                await update(tool) { $0.step = "Installing \(label) with \(attempt.label)" }
                result = await dependencies.runner.run(attempt.argv, environment: env, cwd: dependencies.home, timeoutMilliseconds: Self.installTimeout) { [weak self] line in
                    Task { await self?.heard(tool, line) }
                }
            }
            if result.ok {
                if tool == "gemini", let privateNode {
                    do { try Self.writeGeminiLauncher(home: dependencies.home, node: privateNode) }
                    catch { reasons.append("Gemini CLI's launch file could not be written"); continue }
                }
                await update(tool) { $0.step = "Checking \(label) starts" }
                await dependencies.resetCaches()
                let after = await dependencies.installed(tool, true)
                if after.runnable != nil {
                    if upgrade, before.runnable != nil {
                        let same = after.version == before.version
                        return await finish(tool, state: "installed", message: same ? "\(label) is already the newest version\(after.version.map { " (\($0))" } ?? "")."
                                                                                : "\(label) is updated\(after.version.map { " to \($0)" } ?? ""). New sessions use it.", version: after.version)
                    }
                    return await finish(tool, state: "installed", message: "\(label) is installed\(after.version.map { " (\($0))" } ?? ""). Next: sign in.", version: after.version)
                }
                reasons.append("\(attempt.label) finished, but \(label) does not start yet")
                continue
            }
            reasons.append(Self.reason(result.output, route: attempt.label))
        }
        let why = reasons.last ?? "the installer stopped"
        let page = BackendAIToolInstallPlan.pages[tool]
        return await finish(tool, state: "failed", message: "\(label) was not installed: \(why). Press Install to try again\(page == nil ? "." : ", or open its page for other ways.")", helpURL: page)
    }

    private struct NodeSetupFailure: Error { let step: String; let reason: String }
    private nonisolated static func nodeSetupReason(_ error: Error) -> String {
        if let failed = error as? NodeSetupFailure { return failed.step + ": " + failed.reason }
        if let failure = error as? ArrivalFailure { return String(describing: failure) }
        let code = error as NSError
        return "error " + String(code.code)
    }

    /// The same verified archive, digest checks and runtime extraction used for arriving Node installs.
    public nonisolated static func prepareGeminiNode(_ requestedRoot: URL) async throws -> String {
        // Seatbelt compares physical paths: macOS's temporary /var folder is /private/var.
        let root = URL(fileURLWithPath: ArrivalNativeSystemPath.path(requestedRoot.standardizedFileURL.path), isDirectory: true)
        let bin = root.appendingPathComponent("runtime/bin")
        if FileManager.default.isExecutableFile(atPath: bin.appendingPathComponent("node").path),
           FileManager.default.isExecutableFile(atPath: bin.appendingPathComponent("npm").path) {
            return bin.appendingPathComponent("npm").path
        }
        #if arch(arm64)
        let platform = "macos-arm64"
        #else
        let platform = "macos-x86_64"
        #endif
        var step = "finding the official download"
        do {
            let manifest = BackendArrivalPrograms.Manifest(toolId: "node", source: .vendor, package: "node", executableNames: ["node"])
            let official = try await resolveArrivalOfficial(manifest, platform: platform)
            let stage = root.deletingLastPathComponent().appendingPathComponent("node-download-" + UUID().uuidString)
            try arrivalMakeDirectory(stage)
            defer { try? FileManager.default.removeItem(at: stage) }
            let archive = stage.appendingPathComponent("node.tar.gz"), tree = stage.appendingPathComponent("tree")
            step = "downloading Node.js"
            try await downloadArrivalOfficial(official.url, to: archive)
            let request = BackendArrivalPrograms.Request(operationId: UUID(), manifest: manifest, package: official.package,
              platform: platform, destination: .appOwned(tree))
            step = "unpacking and checking Node.js"
            try await arrivalPrepareRuntime(request, official: official, package: archive, tree: tree, io: .official)
            step = "putting Node.js in place"
            try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
            // A failed earlier download has no executable; keep its files for inspection rather than overwrite them.
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.moveItem(at: root, to: root.deletingLastPathComponent().appendingPathComponent("gemini-node-incomplete-" + UUID().uuidString))
            }
            try FileManager.default.moveItem(at: tree, to: root)
            return bin.appendingPathComponent("npm").path
        } catch { throw NodeSetupFailure(step: step, reason: nodeSetupReason(error)) }
    }

    private nonisolated static func writeGeminiLauncher(home: String, node: String) throws {
        let prefix = URL(fileURLWithPath: home).appendingPathComponent(".local")
        let package = prefix.appendingPathComponent("lib/node_modules/@google/gemini-cli")
        let metadata = try NativeRPCValue.parseJSON(Data(contentsOf: package.appendingPathComponent("package.json")))
        guard metadata["name"].string == "@google/gemini-cli", let bin = metadata["bin"]["gemini"].string,
          arrivalRelative(bin) else { throw ArrivalFailure.integrity }
        let target = package.appendingPathComponent(bin)
        _ = try arrivalDigest(target)
        let launcher = prefix.appendingPathComponent("bin/gemini")
        let runtimeBin = URL(fileURLWithPath: node).deletingLastPathComponent().path
        let text = "#!/bin/sh\nexport PATH=" + arrivalShellLiteral(runtimeBin) + ":\"$PATH\"\nexec " + arrivalShellLiteral(node) + " " + arrivalShellLiteral(target.path) + " \"$@\"\n"
        let stage = launcher.deletingLastPathComponent().appendingPathComponent(".gemini-" + UUID().uuidString)
        try Data(text.utf8).write(to: stage, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stage.path)
        defer { try? FileManager.default.removeItem(at: stage) }
        guard rename(stage.path, launcher.path) == 0 else { throw ArrivalFailure.destination }
    }

    private func runScript(_ tool: String, _ attempt: BackendAIToolInstallPlan.Attempt, environment: [String: String]) async -> (ok: Bool, output: String) {
        guard let address = attempt.scriptURL, let shell = attempt.shell else { return (false, "no installer address") }
        let label = CodingAICatalog.label(tool)
        let file = dependencies.scratch.appendingPathComponent("install-\(tool)-\(UUID().uuidString.prefix(8)).sh")
        defer { try? FileManager.default.removeItem(at: file) }
        do { try FileManager.default.createDirectory(at: dependencies.scratch, withIntermediateDirectories: true) }
        catch { return (false, "Terminal Deck could not make its download folder: " + error.localizedDescription) }
        await update(tool) { $0.step = "Downloading \(label)’s official installer" }
        let fetched = await dependencies.runner.run(["/usr/bin/curl", "-fsSL", "--proto", "=https", "--tlsv1.2", "--retry", "2", "-o", file.path, address],
                                                    environment: environment, cwd: dependencies.home, timeoutMilliseconds: Self.downloadTimeout) { _ in }
        guard fetched.ok else { return (false, "download: " + fetched.output) }
        await update(tool) { $0.step = "Installing \(label) (this can take a few minutes)" }
        return await dependencies.runner.run([shell, file.path], environment: environment, cwd: dependencies.home, timeoutMilliseconds: Self.installTimeout) { [weak self] line in
            Task { await self?.heard(tool, line) }
        }
    }

    /// The plain reason an attempt stopped.
    static func reason(_ output: String, route: String) -> String {
        let lower = output.lowercased()
        if lower.contains("could not resolve host") || lower.contains("failed to connect") || lower.contains("network is unreachable") || lower.contains("timed out") && lower.contains("curl") {
            return "this Mac could not reach the download (check the internet connection)"
        }
        if lower.contains("eacces") || lower.contains("permission denied") || lower.contains("operation not permitted") || lower.contains("sudo") || lower.contains("password") {
            return "\(route) needs your Mac password for that folder, and Terminal Deck never uses admin rights for you"
        }
        if lower.contains("no space left") { return "the Mac's disk is full" }
        if lower.contains("stopped: it took longer") { return "it took too long and was stopped" }
        let last = output.components(separatedBy: .newlines).map(clean).last { !$0.isEmpty }
        return last.map { "\(route) said: \($0)" } ?? "\(route) stopped without saying why"
    }

    /// The UI's channels: start, and read where it stands. Progress arrives as `ai-tools:install-progress`.
    public static func register(registry: NativeChannelRegistry, ownerID: String, installer: BackendAIToolInstaller,
                                policy: @escaping NativeChannelRegistry.Policy) async throws -> (invokes: [String], sends: [String], events: [String]) {
        try await registry.register("ai-tools:install", ownerID: ownerID, policy: policy) { context, args in
            try await installer.start(context.argument(0, in: args).string ?? "", upgrade: context.argument(1, in: args)["upgrade"].bool == true).wire
        }
        try await registry.register("ai-tools:install-state", ownerID: ownerID, policy: policy) { context, args in
            if let tool = context.argument(0, in: args).string { return try await installer.status(tool).wire }
            return .array(await installer.all().map(\.wire))
        }
        return (channels, [], [progressEvent])
    }
}

extension BackendAIToolInstaller {
  public enum ArrivalFailure: Error, Equatable, Sendable {
    case unavailable, untrustedPackage, destination, integrity, busy, version, changed, approval, osConsent
  }
  public struct ArrivalOfficialPackage: Sendable, Equatable {
    public enum Layout: Sendable, Equatable { case executable, tarExecutable(String), zipExecutable(String), nodeRuntime, nodePackage(ArrivalNodePackage) }
    public let package: BackendArrivalPrograms.Package
    public let url: URL
    public let bytes: Int64
    public let executableName: String
    public let layout: Layout
    public init(package: BackendArrivalPrograms.Package, url: URL, bytes: Int64,
      executableName: String, layout: Layout) {
      self.package = package
      self.url = url
      self.bytes = bytes
      self.executableName = executableName
      self.layout = layout
    }
  }
  /// These are IO seams of the retained installer, not another installer. Hashing,
  /// request binding, the destination lease and activation always stay in this owner.
  public struct ArrivalIO: Sendable {
    public let resolve: @Sendable (BackendArrivalPrograms.Manifest, String) async throws -> ArrivalOfficialPackage
    public let download: @Sendable (URL, URL) async throws -> Void
    public let unpack: @Sendable (ArrivalOfficialPackage, URL, URL) async throws -> Void
    public let version: @Sendable (URL, String, URL) async throws -> String?
    public let metadata: ArrivalMetadataIO
    public let runner: any BackendAIToolInstallRunning
    public let helper: @Sendable (BackendArrivalPrograms.Request, BackendArrivalPrograms.Artifact,
      NativeRPCContext?, CloudArrivalWriteLifetime) async throws -> BackendArrivalPrograms.Observation
    public init(resolve: @escaping @Sendable (BackendArrivalPrograms.Manifest, String) async throws -> ArrivalOfficialPackage,
      download: @escaping @Sendable (URL, URL) async throws -> Void,
      unpack: @escaping @Sendable (ArrivalOfficialPackage, URL, URL) async throws -> Void,
      version: @escaping @Sendable (URL, String, URL) async throws -> String?,
      metadata: ArrivalMetadataIO = .official,
      runner: any BackendAIToolInstallRunning = BackendAIToolInstallProcessRunner(),
      helper: @escaping @Sendable (BackendArrivalPrograms.Request, BackendArrivalPrograms.Artifact,
        NativeRPCContext?, CloudArrivalWriteLifetime) async throws -> BackendArrivalPrograms.Observation = BackendArrivalHelperInstall.install) {
      self.resolve = resolve
      self.download = download
      self.unpack = unpack
      self.version = version
      self.metadata = metadata
      self.runner = runner
      self.helper = helper
    }
    public static let official = Self(resolve: BackendAIToolInstaller.resolveArrivalOfficial,
      download: BackendAIToolInstaller.downloadArrivalOfficial,
      unpack: BackendAIToolInstaller.unpackArrivalOfficial,
      version: BackendAIToolInstaller.probeArrivalVersion)
  }
  public struct ArrivalOwnership: Sendable {
    public let id: UUID
    public let toolsRoot: URL
    public let authority: BackendArrivalW4AI.Authority
    public let disposition: @Sendable (BackendArrivalPrograms.Manifest) async throws -> BackendArrivalPrograms.Disposition
    public let authorize: @Sendable (BackendArrivalPrograms.Request, NativeRPCContext?) async throws -> Bool
    public let consent: @Sendable (BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Consent
    /// The caller supplies the real file exclusion and rechecks marks/choice and
    /// expected original revision HERE. The installer nests its account/attachment
    /// guard only around the synchronous write, never across an await. If the
    /// owner already holds the account (B1.withPlacement), it first enters
    /// Authority.withAttachmentMutation(under:) before invoking this operation.
    public let withOwnerMutation: @Sendable (BackendArrivalPrograms.Request, () throws -> Void) throws -> Void
    public init(id: UUID = UUID(), toolsRoot: URL, authority: BackendArrivalW4AI.Authority,
      disposition: @escaping @Sendable (BackendArrivalPrograms.Manifest) async throws -> BackendArrivalPrograms.Disposition,
      authorize: @escaping @Sendable (BackendArrivalPrograms.Request, NativeRPCContext?) async throws -> Bool,
      consent: @escaping @Sendable (BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Consent,
      withOwnerMutation: @escaping @Sendable (BackendArrivalPrograms.Request, () throws -> Void) throws -> Void) {
      self.id = id
      self.toolsRoot = toolsRoot
      self.authority = authority
      self.disposition = disposition
      self.authorize = authorize
      self.consent = consent
      self.withOwnerMutation = withOwnerMutation
    }
  }
  private struct ArrivalResolved: Sendable, Equatable {
    let manifest: BackendArrivalPrograms.Manifest
    let platform: String
    let official: ArrivalOfficialPackage
  }
  private struct ArrivalStage: Sendable {
    let binding: UUID
    let request: BackendArrivalPrograms.Request
    let official: ArrivalOfficialPackage
    let directory: URL
    let file: URL
  }
  private struct ArrivalReceipt: Codable, Equatable, Sendable {
    let tool: String
    let version: String
    let platform: String
    let packageSHA256: String
    let executableSHA256: String
    var portableTreeSHA256: String? = nil
  }
  /// Kept only after a full verification (official package resolved, rebuilt and probed). A later
  /// start compares this mark with the live link, the receipt and the two hashes, offline.
  private struct ArrivalMark: Codable, Equatable, Sendable {
    let tool: String
    let platform: String
    let source: String
    let package: String
    let version: String
    let executableName: String
    let link: String
    let packageSHA256: String
    let executableSHA256: String
    var portableTreeSHA256: String? = nil
  }
  private nonisolated static let arrivalMarkName = ".arrival-verified.json"

  public func arrival(ownership: ArrivalOwnership, io: ArrivalIO = .official) -> BackendCloudToolsInstallers.Arrival {
    arrivalBindings[ownership.id] = .init(ownership: ownership, io: io)
    return .init(disposition: ownership.disposition,
      confirmed: { manifest, platform in try await self.arrivalConfirmed(manifest, platform: platform, ownership: ownership) },
      resolveOfficial: { manifest, platform in try await self.arrivalResolve(manifest, platform: platform, ownership: ownership, io: io) },
      observe: { request in try await self.arrivalObserveTracked(request, ownership: ownership, io: io) },
      authorize: { request, rpc in try await self.arrivalAuthorize(request, rpc: rpc, ownership: ownership) },
      osConsent: ownership.consent,
      stageVerified: { request in try await self.arrivalStageTracked(request, ownership: ownership, io: io) },
      codingAI: { request, artifact in
        // The retained coordinator has already used this adapter's authorize
        // port. Preserve that API; direct G48 callers use its own admission gate.
        _ = try await self.arrivalRunStaged(request, artifact: artifact, ownership: ownership, io: io)
        return .completed
      }, helper: { request, artifact in
        _ = try await self.arrivalInstall(request, artifact: artifact,
          rpc: await self.arrivalApprovedRPC(request))
        return .completed
      }, changed: { snapshot in await self.arrivalReport(snapshot) })
  }

  private func arrivalReport(_ snapshot: BackendArrivalPrograms.Snapshot) async {
    for row in snapshot.programs {
      var status = statuses[row.toolId] ?? Status(tool: row.toolId)
      status.state = row.state == .ready ? "installed" : row.reason == .installing ? "running" : "needs"
      status.step = row.state == .ready ? "Installed" : row.reason == .installing ? "Installing" : "Waiting"
      switch row.reason {
      case nil: status.message = "The installed program was verified."
      case .osConsent: status.message = "This program needs your macOS approval or store purchase on this Mac."
      case .approval: status.message = "This install is waiting for your approval."
      case .installing: status.message = "Installing the verified official package on this Mac."
      case .syncOff: status.message = "Settings sync is off on this Mac."
      case .notOnThisDevice: status.message = "This program is not required on this Mac."
      default: status.message = "This program could not be verified (" + (row.reason?.rawValue ?? "unavailable") + ")."
      }
      if statuses[row.toolId] != status {
        statuses[row.toolId] = status
        await dependencies.publish(status.wire)
      }
    }
  }

  public func arrivalObservation(ownership: ArrivalOwnership) throws -> BackendArrivalW4AI.Observation {
    try ownership.authority.checkSynchronous()
    let id = UUID()
    let stream = AsyncStream<BackendArrivalW4AI.Event>.makeStream()
    arrivalObservers[id] = .init(binding: ownership.id, continuation: stream.continuation)
    return .init(events: stream.stream, cancel: {
      await self.cancelArrivalObservation(id, binding: ownership.id)
    })
  }
  private func cancelArrivalObservation(_ id: UUID, binding: UUID) async {
    guard arrivalObservers[id] != nil else { return }
    // Revoke only this graph. Draining happens outside every synchronous writer lock.
    arrivalBindings.removeValue(forKey: binding)?.ownership.authority.stop()
    let drains = arrivalDrains.values.filter { $0.binding == binding }
    for drain in drains { drain.cancel() }
    for drain in drains { await drain.wait() }
    arrivalApprovals = arrivalApprovals.filter { $0.value.binding != binding }
    let resolutionPrefix = binding.uuidString + "/"
    for (key, job) in arrivalResolutions where key.hasPrefix(resolutionPrefix) {
      job.task.cancel()
      _ = await job.task.result
      arrivalResolutions[key] = nil
    }
    arrivalObservers.removeValue(forKey: id)?.continuation.finish()
    for (key, stage) in arrivalStages where stage.binding == binding {
      // Only private staging is released, even after this account's fence closed.
      do { try FileManager.default.removeItem(at: stage.directory) }
      catch { /* A failed cleanup is retained in the same installer for retry. */ continue }
      arrivalStages[key] = nil
    }
    let prefix = binding.uuidString + "/"
    arrivalPackages = arrivalPackages.filter { !$0.key.hasPrefix(prefix) }
  }
  private func arrivalResolve(_ manifest: BackendArrivalPrograms.Manifest, platform: String,
    ownership: ArrivalOwnership, io: ArrivalIO) async throws -> BackendArrivalPrograms.Package {
    try await ownership.authority.check()
    try BackendArrivalPrograms.validate(manifest)
    guard try await ownership.disposition(manifest) == .required else { throw ArrivalFailure.changed }
    try await ownership.authority.check()
    guard arrivalBindings[ownership.id] != nil else { throw ArrivalFailure.unavailable }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let selection = SHA256.hash(data: try encoder.encode(manifest)).map { String(format: "%02x", $0) }.joined()
    let resolutionKey = ownership.id.uuidString + "/" + platform + "/" + selection
    let job: ArrivalResolutionJob
    if let retained = arrivalResolutions[resolutionKey] { job = retained }
    else {
      job = .init(id: UUID(), task: Task { try await io.resolve(manifest, platform) })
      arrivalResolutions[resolutionKey] = job
    }
    let found: ArrivalOfficialPackage
    do { found = try await withTaskCancellationHandler { try await job.task.value } onCancel: { job.task.cancel() } }
    catch {
      if arrivalResolutions[resolutionKey]?.id == job.id { arrivalResolutions[resolutionKey] = nil }
      throw error
    }
    try await ownership.authority.check()
    guard found.package.source == manifest.source,
      found.package.package == (manifest.platformPackages[platform] ?? manifest.package),
      manifest.version == nil || manifest.version == found.package.version,
      manifest.verification.sha256 == nil || manifest.verification.sha256 == found.package.sha256,
      Self.arrivalHash(found.package.sha256), found.bytes > 0,
      manifest.executableNames.contains(found.executableName), Self.arrivalLeaf(found.executableName),
      Self.arrivalOfficialURL(found.url), Self.arrivalExactVersion(found.package.version), !found.package.artifactId.isEmpty else { throw ArrivalFailure.untrustedPackage }
    let key = ownership.id.uuidString + "/" + platform + "/" + manifest.toolId + "/" + found.package.artifactId
    let resolved = ArrivalResolved(manifest: manifest, platform: platform, official: found)
    if let previous = arrivalPackages[key], previous != resolved { throw ArrivalFailure.changed }
    arrivalPackages[key] = resolved
    return found.package
  }
  private func arrivalOfficial(_ request: BackendArrivalPrograms.Request, ownership: ArrivalOwnership) throws -> ArrivalOfficialPackage {
    guard let resolved = arrivalPackages[ownership.id.uuidString + "/" + request.platform + "/" + request.manifest.toolId + "/" + request.package.artifactId],
      resolved.manifest == request.manifest, resolved.platform == request.platform,
      resolved.official.package == request.package,
      request.package.source == request.manifest.source,
      request.package.package == (request.manifest.platformPackages[request.platform] ?? request.manifest.package),
      request.manifest.version == nil || request.manifest.version == request.package.version,
      request.manifest.executableNames.contains(resolved.official.executableName) else { throw ArrivalFailure.untrustedPackage }
    return resolved.official
  }
  private nonisolated static func arrivalDestination(_ request: BackendArrivalPrograms.Request, ownership: ArrivalOwnership) throws -> URL {
    try BackendArrivalPrograms.validate(request.manifest)
    guard (BackendAIToolInstallPlan.tools + ["gh", "node"]).contains(request.manifest.toolId), !request.manifest.requiresOSConsent,
      case .appOwned(let destination) = request.destination,
      ownership.toolsRoot.isFileURL, ownership.toolsRoot.path.hasPrefix("/"), ownership.toolsRoot.path != "/",
      ownership.toolsRoot.standardizedFileURL.path == ownership.toolsRoot.path,
      destination == ownership.toolsRoot.appendingPathComponent(request.manifest.toolId, isDirectory: true) else {
      throw ArrivalFailure.destination
    }
    try arrivalNoLinks(ownership.toolsRoot)
    try arrivalNoLinks(destination)
    return destination
  }
  private func arrivalStage(_ request: BackendArrivalPrograms.Request, ownership: ArrivalOwnership,
    io: ArrivalIO) async throws -> BackendArrivalPrograms.Artifact {
    try await ownership.authority.check()
    guard try await ownership.disposition(request.manifest) == .required else { throw ArrivalFailure.changed }
    try await ownership.authority.check()
    if case .appOwned = request.destination { _ = try Self.arrivalDestination(request, ownership: ownership) }
    let official = try arrivalOfficial(request, ownership: ownership)
    let id = UUID().uuidString
    let directory = dependencies.scratch.appendingPathComponent("arrival-" + id, isDirectory: true)
    try Self.arrivalMakeDirectory(directory)
    let file = directory.appendingPathComponent("package")
    do {
      try await io.download(official.url, file)
      try await ownership.authority.check()
      let physical = try Self.arrivalDigest(file)
      guard physical.sha256 == official.package.sha256, physical.bytes == official.bytes else { throw ArrivalFailure.integrity }
      let reference = "b5-stage:" + id
      arrivalStages[reference] = .init(binding: ownership.id, request: request, official: official, directory: directory, file: file)
      return .init(reference: reference, sha256: physical.sha256)
    } catch {
      do { try FileManager.default.removeItem(at: directory) }
      catch { throw ArrivalFailure.unavailable }
      throw error
    }
  }
  private func arrivalInstall(_ request: BackendArrivalPrograms.Request, artifact: BackendArrivalPrograms.Artifact,
    ownership: ArrivalOwnership, io: ArrivalIO) async throws -> BackendArrivalPrograms.InstallResult {
    try await ownership.authority.check()
    let destination = try Self.arrivalDestination(request, ownership: ownership)
    let official = try arrivalOfficial(request, ownership: ownership)
    guard let stage = arrivalStages[artifact.reference], stage.binding == ownership.id,
      stage.request == request, stage.official == official, artifact.sha256 == request.package.sha256 else {
      throw ArrivalFailure.integrity
    }
    let busyKey = destination.path
    guard jobs[request.manifest.toolId] == nil, arrivalBusy.insert(busyKey).inserted else { throw ArrivalFailure.busy }
    defer {
      arrivalBusy.remove(busyKey)
      for observer in arrivalObservers.values where observer.binding == ownership.id { observer.continuation.yield(.installerFinished(toolId: request.manifest.toolId, operationId: request.operationId)) }
    }
    let target = destination.appendingPathComponent(official.executableName)
    let expected = try Self.arrivalLinkRevision(target)
    if let expected {
      let parts = expected.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
      guard parts.count == 3, parts[0] == ".arrival", Self.arrivalHash(parts[1]), parts[2] == official.executableName else {
        throw ArrivalFailure.destination
      }
    }
    let physical = try Self.arrivalDigest(stage.file)
    guard physical.sha256 == request.package.sha256, physical.bytes == official.bytes else { throw ArrivalFailure.integrity }
    if case .nodeRuntime = official.layout {
      return try await arrivalInstallNode(request, artifact: artifact, stage: stage, node: nil,
        destination: destination, expected: expected, ownership: ownership, io: io)
    }
    if case .nodePackage(let node) = official.layout {
      return try await arrivalInstallNode(request, artifact: artifact, stage: stage, node: node,
        destination: destination, expected: expected, ownership: ownership, io: io)
    }
    let executable = stage.directory.appendingPathComponent("executable")
    try await io.unpack(official, stage.file, executable)
    try await ownership.authority.check()
    let unpacked = try Self.arrivalDigest(executable)
    guard unpacked.bytes > 0 else { throw ArrivalFailure.integrity }
    guard try await io.version(executable, request.manifest.toolId, stage.directory) == request.package.version else {
      throw ArrivalFailure.version
    }
    try await ownership.authority.check()
    guard try await ownership.disposition(request.manifest) == .required else { throw ArrivalFailure.changed }
    let receipt = ArrivalReceipt(tool: request.manifest.toolId, version: request.package.version, platform: request.platform,
      packageSHA256: physical.sha256, executableSHA256: unpacked.sha256)
    try ownership.withOwnerMutation(request) {
      try ownership.authority.withMutation {
        try Self.arrivalWithDestinationLock(destination) { destinationFD in
          guard try Self.arrivalLinkRevision(target) == expected,
            try Self.arrivalDigest(stage.file).sha256 == physical.sha256,
            try Self.arrivalDigest(executable).sha256 == unpacked.sha256 else { throw ArrivalFailure.changed }
          try Self.arrivalActivate(package: stage.file, executable: executable, receipt: receipt,
            destinationFD: destinationFD, name: official.executableName)
        }
      }
    }
    // Completion is a fresh physical observation; neither an exit code nor the
    // installer progress status can make the program ready.
    guard let observed = try await arrivalObserve(request, ownership: ownership, io: io),
      observed.version == request.package.version, observed.executableVerified, observed.packageVerified else {
      throw ArrivalFailure.integrity
    }
    await dependencies.resetCaches()
    return .completed
  }
  /// A program already installed at the wanted version is confirmed from disk: no resolve, no
  /// download, no unpack, no version run. Anything that does not match falls back to the full path.
  private func arrivalConfirmed(_ manifest: BackendArrivalPrograms.Manifest, platform: String,
    ownership: ArrivalOwnership) async throws -> Bool {
    try await ownership.authority.check()
    try BackendArrivalPrograms.validate(manifest)
    guard arrivalBindings[ownership.id] != nil, (BackendAIToolInstallPlan.tools + ["gh", "node"]).contains(manifest.toolId),
      !manifest.requiresOSConsent, manifest.source != .winget,
      try await ownership.disposition(manifest) == .required else { return false }
    try await ownership.authority.check()
    let confirmed: Bool
    do {
      try Self.arrivalNoLinks(ownership.toolsRoot)
      let destination = ownership.toolsRoot.appendingPathComponent(manifest.toolId, isDirectory: true)
      try Self.arrivalNoLinks(destination)
      guard let bytes = try BackendAccountFiles.boundedRead(destination.appendingPathComponent(Self.arrivalMarkName), maximum: 16_384) else { return false }
      let mark = try JSONDecoder().decode(ArrivalMark.self, from: bytes)
      let parts = mark.link.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
      guard mark.tool == manifest.toolId, mark.platform == platform, mark.source == manifest.source.rawValue,
        mark.package == (manifest.platformPackages[platform] ?? manifest.package),
        manifest.version == nil || manifest.version == mark.version, Self.arrivalExactVersion(mark.version),
        manifest.verification.sha256 == nil || manifest.verification.sha256 == mark.packageSHA256,
        manifest.executableNames.contains(mark.executableName), Self.arrivalLeaf(mark.executableName),
        Self.arrivalHash(mark.packageSHA256), Self.arrivalHash(mark.executableSHA256),
        parts.count == 3, parts[0] == ".arrival", Self.arrivalHash(parts[1]), parts[2] == mark.executableName,
        try Self.arrivalLinkRevision(destination.appendingPathComponent(mark.executableName)) == mark.link else { return false }
      let root = destination.appendingPathComponent(".arrival/" + parts[1], isDirectory: true)
      try Self.arrivalNoLinks(root)
      guard let receiptBytes = try BackendAccountFiles.boundedRead(root.appendingPathComponent("receipt.json"), maximum: 16_384) else { return false }
      let receipt = try JSONDecoder().decode(ArrivalReceipt.self, from: receiptBytes)
      guard receipt.tool == mark.tool, receipt.platform == platform, receipt.version == mark.version,
        receipt.packageSHA256 == mark.packageSHA256, receipt.executableSHA256 == mark.executableSHA256,
        receipt.portableTreeSHA256 == mark.portableTreeSHA256 else { return false }
      let package = try Self.arrivalDigest(root.appendingPathComponent("package"))
      let executable = try Self.arrivalDigest(root.appendingPathComponent(mark.executableName))
      confirmed = package.sha256 == mark.packageSHA256 && executable.sha256 == mark.executableSHA256
    } catch is CancellationError { throw CancellationError() }
    catch { return false }
    try await ownership.authority.check()
    return confirmed
  }
  private func arrivalKeepMark(_ request: BackendArrivalPrograms.Request, ownership: ArrivalOwnership,
    observed: BackendArrivalPrograms.Observation) {
    do {
      let destination = try Self.arrivalDestination(request, ownership: ownership)
      let official = try arrivalOfficial(request, ownership: ownership)
      guard let link = try Self.arrivalLinkRevision(destination.appendingPathComponent(official.executableName)) else { return }
      let root = destination.appendingPathComponent(".arrival/" + Self.arrivalVersionIdentity(official), isDirectory: true)
      guard link == ".arrival/" + Self.arrivalVersionIdentity(official) + "/" + official.executableName,
        let bytes = try BackendAccountFiles.boundedRead(root.appendingPathComponent("receipt.json"), maximum: 16_384) else { return }
      let receipt = try JSONDecoder().decode(ArrivalReceipt.self, from: bytes)
      guard receipt.version == observed.version, receipt.packageSHA256 == observed.packageSHA256 else { return }
      let mark = ArrivalMark(tool: receipt.tool, platform: request.platform, source: request.package.source.rawValue,
        package: request.package.package, version: receipt.version, executableName: official.executableName, link: link,
        packageSHA256: receipt.packageSHA256, executableSHA256: receipt.executableSHA256,
        portableTreeSHA256: receipt.portableTreeSHA256)
      let file = destination.appendingPathComponent(Self.arrivalMarkName)
      if let existing = try BackendAccountFiles.boundedRead(file, maximum: 16_384),
        (try? JSONDecoder().decode(ArrivalMark.self, from: existing)) == mark { return }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      try encoder.encode(mark).write(to: file, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    } catch {
      CloudSyncDiagnostics.shared.info("AI programs on this Mac: " + request.manifest.toolId
        + " was verified but its local mark could not be kept (" + String(describing: error) + ")")
    }
  }
  private func arrivalObserve(_ request: BackendArrivalPrograms.Request, ownership: ArrivalOwnership,
    io: ArrivalIO) async throws -> BackendArrivalPrograms.Observation? {
    guard let observed = try await arrivalObserveFull(request, ownership: ownership, io: io) else { return nil }
    if observed.packageVerified, observed.executableVerified { arrivalKeepMark(request, ownership: ownership, observed: observed) }
    return observed
  }
  private func arrivalObserveFull(_ request: BackendArrivalPrograms.Request, ownership: ArrivalOwnership,
    io: ArrivalIO) async throws -> BackendArrivalPrograms.Observation? {
    try await ownership.authority.check()
    guard try await ownership.disposition(request.manifest) == .required else { throw ArrivalFailure.changed }
    try await ownership.authority.check()
    let destination = try Self.arrivalDestination(request, ownership: ownership)
    let official = try arrivalOfficial(request, ownership: ownership)
    let active = destination.appendingPathComponent(official.executableName)
    guard let link = try Self.arrivalLinkRevision(active) else { return nil }
    let versionID = Self.arrivalVersionIdentity(official)
    let expected = ".arrival/" + versionID + "/" + official.executableName
    if link != expected {
      let parts = link.split(separator: "/", omittingEmptySubsequences: false)
      guard parts.count == 3, parts[0] == ".arrival", Self.arrivalHash(String(parts[1])),
        parts[2] == official.executableName else { throw ArrivalFailure.destination }
      return nil
    }
    let versionRoot = destination.appendingPathComponent(".arrival/" + versionID, isDirectory: true)
    try Self.arrivalNoLinks(versionRoot)
    let file = versionRoot.appendingPathComponent(official.executableName)
    let packageFile = versionRoot.appendingPathComponent("package")
    let receiptFile = versionRoot.appendingPathComponent("receipt.json")
    if case .nodeRuntime = official.layout {
      return try await arrivalObserveNode(request, official: official, node: nil, root: versionRoot,
        active: active, expected: expected, ownership: ownership, io: io)
    }
    if case .nodePackage(let node) = official.layout {
      return try await arrivalObserveNode(request, official: official, node: node, root: versionRoot,
        active: active, expected: expected, ownership: ownership, io: io)
    }
    guard let bytes = try BackendAccountFiles.boundedRead(receiptFile, maximum: 16_384) else { throw ArrivalFailure.integrity }
    let receipt = try JSONDecoder().decode(ArrivalReceipt.self, from: bytes)
    let package = try Self.arrivalDigest(packageFile), executable = try Self.arrivalDigest(file)
    guard receipt.tool == request.manifest.toolId, receipt.platform == request.platform,
      receipt.version == request.package.version, receipt.packageSHA256 == package.sha256,
      package.sha256 == request.package.sha256, package.bytes == official.bytes,
      receipt.executableSHA256 == executable.sha256 else { throw ArrivalFailure.integrity }
    // Re-derive from the retained, freshly hashed official package. A receipt
    // edited to echo an incoming digest is never independent executable evidence.
    let verification = dependencies.scratch.appendingPathComponent("arrival-observe-" + UUID().uuidString, isDirectory: true)
    try Self.arrivalMakeDirectory(verification)
    let derived = verification.appendingPathComponent("executable")
    do {
      try await io.unpack(official, packageFile, derived)
      try await ownership.authority.check()
      guard try Self.arrivalDigest(derived).sha256 == executable.sha256,
        try await io.version(file, request.manifest.toolId, verification) == request.package.version else { throw ArrivalFailure.version }
      try await ownership.authority.check()
      guard try Self.arrivalLinkRevision(active) == expected,
        try Self.arrivalDigest(file).sha256 == executable.sha256 else { throw ArrivalFailure.changed }
      try FileManager.default.removeItem(at: verification)
      return .init(version: receipt.version, packageSHA256: package.sha256, executableName: official.executableName,
        executable: file, packageVerified: true, executableVerified: true)
    } catch {
      do { try FileManager.default.removeItem(at: verification) }
      catch { throw ArrivalFailure.unavailable }
      throw error
    }
  }

  public nonisolated static func arrivalDigest(_ file: URL) throws -> (sha256: String, bytes: Int64) {
    let parent = try arrivalOpenDirectory(file.deletingLastPathComponent())
    defer { close(parent) }
    let fd = openat(parent, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalFailure.integrity }
    defer { close(fd) }
    return try arrivalDigestDescriptor(fd)
  }
  private nonisolated static func arrivalDigestDescriptor(_ fd: Int32) throws -> (sha256: String, bytes: Int64) {
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ArrivalFailure.integrity }
    var hash = SHA256(), bytes: Int64 = 0
    var buffer = [UInt8](repeating: 0, count: 256 * 1024)
    while true {
      try Task.checkCancellation()
      let count = read(fd, &buffer, buffer.count)
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { throw ArrivalFailure.integrity }
      if count == 0 { break }
      hash.update(data: Data(buffer.prefix(count)))
      bytes += Int64(count)
    }
    var after = stat()
    guard fstat(fd, &after) == 0, after.st_size == bytes, after.st_size == info.st_size,
      after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
      after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else { throw ArrivalFailure.changed }
    return (hash.finalize().map { String(format: "%02x", $0) }.joined(), bytes)
  }
  private nonisolated static func arrivalLeaf(_ value: String) -> Bool {
    !value.isEmpty && value != "." && value != ".." && !value.hasPrefix("-") &&
      !value.contains(where: { $0 == "/" || $0 == "\\" || $0 == "\0" || $0.isNewline })
  }
  private nonisolated static func arrivalHash(_ value: String) -> Bool {
    value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
  private nonisolated static func arrivalNoLinks(_ url: URL) throws {
    let path = ArrivalNativeSystemPath.path(url.path)
    guard url.isFileURL, path.hasPrefix("/"), ArrivalNativeSystemPath.path(url.standardizedFileURL.path) == path else { throw ArrivalFailure.destination }
    var parent = URL(fileURLWithPath: "/", isDirectory: true)
    for part in path.split(separator: "/").map(String.init) {
      parent.appendPathComponent(part)
      var info = stat()
      if lstat(parent.path, &info) == 0 {
        guard info.st_mode & S_IFMT == S_IFDIR else { throw ArrivalFailure.destination }
      } else if errno != ENOENT { throw ArrivalFailure.destination }
    }
  }
  private nonisolated static func arrivalMakeDirectory(_ directory: URL) throws {
    let fd = try arrivalOpenDirectory(directory, create: true)
    close(fd)
  }
  private nonisolated static func arrivalLinkRevision(_ file: URL) throws -> String? {
    var info = stat()
    guard lstat(file.path, &info) == 0 else {
      if errno == ENOENT { return nil }
      throw ArrivalFailure.destination
    }
    guard info.st_mode & S_IFMT == S_IFLNK else { throw ArrivalFailure.destination }
    return try FileManager.default.destinationOfSymbolicLink(atPath: file.path)
  }
  private nonisolated static func arrivalOpenDirectory(_ directory: URL, create: Bool = false) throws -> Int32 {
    let path = ArrivalNativeSystemPath.path(directory.path)
    guard directory.isFileURL, path.hasPrefix("/"), ArrivalNativeSystemPath.path(directory.standardizedFileURL.path) == path else {
      throw ArrivalFailure.destination
    }
    var fd = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalFailure.destination }
    do {
      for name in path.split(separator: "/").map(String.init) {
        let next = try arrivalDirectoryAt(fd, name: name, create: create)
        close(fd)
        fd = next
      }
      return fd
    } catch { close(fd); throw error }
  }
  private nonisolated static func arrivalDirectoryAt(_ parent: Int32, name: String, create: Bool) throws -> Int32 {
    guard PortablePath.validSegment(name) else { throw ArrivalFailure.destination }
    if create, mkdirat(parent, name, 0o700) != 0, errno != EEXIST { throw ArrivalFailure.destination }
    let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalFailure.destination }
    return fd
  }
  private nonisolated static func arrivalWithDestinationLock(_ destination: URL, _ operation: (Int32) throws -> Void) throws {
    let directory = try arrivalOpenDirectory(destination, create: true)
    defer { close(directory) }
    let fd = openat(directory, ".arrival.lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ArrivalFailure.busy }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ArrivalFailure.busy }
    defer { flock(fd, LOCK_UN) }
    try operation(directory)
  }
  private nonisolated static func arrivalCopy(_ source: URL, directory: Int32, name: String, mode: mode_t) throws {
    let parent = try arrivalOpenDirectory(source.deletingLastPathComponent())
    defer { close(parent) }
    let input = openat(parent, source.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard input >= 0 else { throw ArrivalFailure.integrity }
    defer { close(input) }
    var info = stat()
    guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw ArrivalFailure.integrity }
    let output = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
    guard output >= 0 else { throw ArrivalFailure.destination }
    defer { close(output) }
    var buffer = [UInt8](repeating: 0, count: 256 * 1024)
    while true {
      try Task.checkCancellation()
      let count = Darwin.read(input, &buffer, buffer.count)
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { throw ArrivalFailure.integrity }
      if count == 0 { break }
      try buffer.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { throw ArrivalFailure.integrity }
        var offset = 0
        while offset < count {
          let written = Darwin.write(output, base.advanced(by: offset), count - offset)
          if written < 0, errno == EINTR { continue }
          guard written > 0 else { throw ArrivalFailure.integrity }
          offset += written
        }
      }
    }
    guard fsync(output) == 0 else { throw ArrivalFailure.integrity }
  }
  private nonisolated static func arrivalWrite(_ bytes: Data, directory: Int32, name: String) throws {
    let fd = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ArrivalFailure.destination }
    defer { close(fd) }
    try bytes.withUnsafeBytes { buffer in
      guard let base = buffer.baseAddress else { return }
      var offset = 0
      while offset < buffer.count {
        let written = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
        if written < 0, errno == EINTR { continue }
        guard written > 0 else { throw ArrivalFailure.integrity }
        offset += written
      }
    }
    guard fsync(fd) == 0 else { throw ArrivalFailure.integrity }
  }
  private nonisolated static func arrivalDigestAt(_ directory: Int32, name: String) throws -> (sha256: String, bytes: Int64) {
    let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalFailure.integrity }
    defer { close(fd) }
    return try arrivalDigestDescriptor(fd)
  }
  private nonisolated static func arrivalActivate(package: URL, executable: URL, receipt: ArrivalReceipt,
    destinationFD: Int32, name: String) throws {
    let versions = try arrivalDirectoryAt(destinationFD, name: ".arrival", create: true)
    defer { close(versions) }
    var info = stat()
    if fstatat(versions, receipt.packageSHA256, &info, AT_SYMLINK_NOFOLLOW) != 0 {
      guard errno == ENOENT else { throw ArrivalFailure.destination }
      let stageName = "stage-" + UUID().uuidString
      let stage = try arrivalDirectoryAt(versions, name: stageName, create: true)
      defer { close(stage) }
      // All activation writes are relative to open directory descriptors;
      // swapping a parent path for a link cannot redirect them outside the root.
      try arrivalCopy(package, directory: stage, name: "package", mode: 0o600)
      try arrivalCopy(executable, directory: stage, name: name, mode: 0o700)
      try arrivalWrite(JSONEncoder().encode(receipt), directory: stage, name: "receipt.json")
      guard try arrivalDigestAt(stage, name: "package").sha256 == receipt.packageSHA256,
        try arrivalDigestAt(stage, name: name).sha256 == receipt.executableSHA256,
        fsync(stage) == 0, renameat(versions, stageName, versions, receipt.packageSHA256) == 0,
        fsync(versions) == 0 else { throw ArrivalFailure.integrity }
    } else {
      let held = try arrivalDirectoryAt(versions, name: receipt.packageSHA256, create: false)
      defer { close(held) }
      guard try arrivalDigestAt(held, name: "package").sha256 == receipt.packageSHA256,
        try arrivalDigestAt(held, name: name).sha256 == receipt.executableSHA256 else { throw ArrivalFailure.integrity }
    }
    let linkName = ".arrival-link-" + UUID().uuidString
    guard symlinkat(".arrival/" + receipt.packageSHA256 + "/" + name, destinationFD, linkName) == 0,
      renameat(destinationFD, linkName, destinationFD, name) == 0,
      fsync(destinationFD) == 0 else { throw ArrivalFailure.destination }
  }
  private nonisolated static func arrivalSync(_ file: URL) throws {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalFailure.integrity }
    defer { close(fd) }
    guard fsync(fd) == 0 else { throw ArrivalFailure.integrity }
  }
}

extension BackendAIToolInstaller {
  private final class ArrivalRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
      completionHandler(request.url.map { Self.allowed($0) } == true ? request : nil)
    }
    static func allowed(_ url: URL) -> Bool {
      guard url.scheme == "https", url.user == nil, url.password == nil, url.fragment == nil,
        url.port == nil || url.port == 443 else { return false }
      guard let host = url.host else { return false }
      return ["downloads.claude.ai", "api.github.com", "github.com", "release-assets.githubusercontent.com",
        "registry.npmjs.org", "nodejs.org", "formulae.brew.sh"].contains(host)
    }
  }
  private nonisolated static func arrivalOfficialURL(_ url: URL) -> Bool {
    guard ArrivalRedirects.allowed(url) else { return false }
    if url.host == "downloads.claude.ai" { return url.path.hasPrefix("/claude-code-releases/") }
    if url.host == "registry.npmjs.org" { return url.path.contains("/-/") && url.path.hasSuffix(".tgz") }
    if url.host == "nodejs.org" { return url.path.hasPrefix("/dist/v") && url.path.hasSuffix(".tar.gz") }
    return url.host == "github.com" && ["/openai/codex/releases/download/", "/cli/cli/releases/download/"].contains(where: url.path.hasPrefix)
  }
  private nonisolated static func arrivalNetwork() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.httpShouldSetCookies = false
    config.timeoutIntervalForRequest = 120
    return URLSession(configuration: config, delegate: ArrivalRedirects(), delegateQueue: nil)
  }
  private nonisolated static func arrivalMetadata(_ url: URL) async throws -> NativeRPCValue {
    guard ArrivalRedirects.allowed(url) else { throw ArrivalFailure.untrustedPackage }
    let session = arrivalNetwork()
    defer { session.invalidateAndCancel() }
    var request = URLRequest(url: url)
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (file, response) = try await session.download(for: request)
    defer { try? FileManager.default.removeItem(at: file) }
    guard let response = response as? HTTPURLResponse, response.statusCode == 200,
      response.url.map(ArrivalRedirects.allowed) == true,
      let bytes = try BackendAccountFiles.boundedRead(file, maximum: 4 * 1024 * 1024) else { throw ArrivalFailure.unavailable }
    return try NativeRPCValue.parseJSON(bytes)
  }
  /// Only exact-version official metadata is accepted. The Cloud manifest is a
  /// request, not a download URL or evidence of a package's digest.
  public nonisolated static func resolveArrivalOfficial(_ manifest: BackendArrivalPrograms.Manifest,
    platform: String) async throws -> ArrivalOfficialPackage {
    try BackendArrivalPrograms.validate(manifest)
    guard platform == "macos-arm64" || platform == "macos-x86_64",
      manifest.source != .winget else {
      throw ArrivalFailure.unavailable
    }
    if manifest.toolId == "gemini" {
      return try await resolveArrivalNodePackage(manifest, platform: platform, metadata: .official)
    }
    guard manifest.source == .vendor else { throw ArrivalFailure.unavailable }
    let version = try await arrivalVendorVersion(manifest, metadata: .official)
    let packageName = manifest.platformPackages[platform] ?? manifest.package
    let digest: String, size: Int64, address: URL, layout: ArrivalOfficialPackage.Layout
    switch manifest.toolId {
    case "claude":
      guard ["claude", "claude-code", "@anthropic-ai/claude-code"].contains(packageName) else { throw ArrivalFailure.untrustedPackage }
      let arch = platform == "macos-arm64" ? "darwin-arm64" : "darwin-x64"
      guard let metadataURL = URL(string: "https://downloads.claude.ai/claude-code-releases/" + version + "/manifest.json"),
        let binaryURL = URL(string: "https://downloads.claude.ai/claude-code-releases/" + version + "/" + arch + "/claude") else {
        throw ArrivalFailure.untrustedPackage
      }
      let metadata = try await arrivalMetadata(metadataURL)
      guard metadata["version"].string == version, let hash = metadata["platforms"][arch]["checksum"].string,
        let bytes = metadata["platforms"][arch]["size"].number, bytes > 0, bytes.rounded() == bytes,
        bytes <= 9_007_199_254_740_991 else { throw ArrivalFailure.untrustedPackage }
      digest = hash
      size = Int64(bytes)
      address = binaryURL
      layout = .executable
    case "codex":
      guard ["codex", "openai/codex", "@openai/codex"].contains(packageName) else { throw ArrivalFailure.untrustedPackage }
      let arch = platform == "macos-arm64" ? "aarch64-apple-darwin" : "x86_64-apple-darwin"
      let name = "codex-" + arch
      let tag = "rust-v" + version
      guard let metadataURL = URL(string: "https://api.github.com/repos/openai/codex/releases/tags/" + tag),
        let binaryURL = URL(string: "https://github.com/openai/codex/releases/download/" + tag + "/" + name + ".tar.gz") else {
        throw ArrivalFailure.untrustedPackage
      }
      let metadata = try await arrivalMetadata(metadataURL)
      let assets = (metadata["assets"].elements ?? []).filter { $0["name"].string == name + ".tar.gz" }
      guard metadata["tag_name"].string == tag, metadata["draft"].bool == false,
        assets.count == 1, let asset = assets.first,
        asset["browser_download_url"].string == binaryURL.absoluteString,
        let hash = asset["digest"].string, hash.hasPrefix("sha256:"),
        let bytes = asset["size"].number, bytes > 0, bytes.rounded() == bytes, bytes <= 9_007_199_254_740_991 else {
        throw ArrivalFailure.untrustedPackage
      }
      digest = String(hash.dropFirst(7))
      size = Int64(bytes)
      address = binaryURL
      layout = .tarExecutable(name)
    case "node":
      guard packageName == "node" else { throw ArrivalFailure.untrustedPackage }
      let arch = platform == "macos-arm64" ? "arm64" : "x64"
      let name = "node-v" + version + "-darwin-" + arch + ".tar.gz"
      let base = try arrivalURL("https://nodejs.org/dist/v" + version + "/")
      let sums = try await arrivalMetadataText(base.appendingPathComponent("SHASUMS256.txt"))
      let matches = sums.components(separatedBy: .newlines).compactMap { line -> String? in
        let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return parts.count == 2 && parts[1] == name ? parts[0] : nil
      }
      guard matches.count == 1, let hash = matches.first, arrivalHash(hash) else { throw ArrivalFailure.untrustedPackage }
      address = base.appendingPathComponent(name)
      // Resolve the exact official archive length after checking its independent SHA256 list.
      // The same verified download helper used by Gemini supplies the package, never a shell installer.
      let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("deck-node-resolve-" + UUID().uuidString).resolvingSymlinksInPath()
      try arrivalMakeDirectory(scratch)
      let file = scratch.appendingPathComponent("node.tar.gz")
      do {
        try await downloadArrivalOfficial(address, to: file)
        let physical = try arrivalDigest(file)
        guard physical.sha256 == hash, physical.bytes > 0 else { throw ArrivalFailure.integrity }
        digest = hash
        size = physical.bytes
        layout = .nodeRuntime
        try FileManager.default.removeItem(at: scratch)
      } catch {
        try? FileManager.default.removeItem(at: scratch)
        throw error
      }
    case "gh":
      guard ["gh", "cli/cli"].contains(packageName) else { throw ArrivalFailure.untrustedPackage }
      let arch = platform == "macos-arm64" ? "arm64" : "amd64"
      let name = "gh_" + version + "_macOS_" + arch
      let metadata = try await arrivalMetadata(arrivalURL("https://api.github.com/repos/cli/cli/releases/tags/v" + version))
      let url = try arrivalURL("https://github.com/cli/cli/releases/download/v" + version + "/" + name + ".zip")
      let assets = (metadata["assets"].elements ?? []).filter { $0["name"].string == name + ".zip" }
      guard metadata["tag_name"].string == "v" + version, metadata["draft"].bool == false,
        assets.count == 1, let asset = assets.first, asset["browser_download_url"].string == url.absoluteString,
        let hash = asset["digest"].string, hash.hasPrefix("sha256:"),
        let bytes = asset["size"].number, bytes > 0, bytes.rounded() == bytes,
        bytes <= 9_007_199_254_740_991 else { throw ArrivalFailure.untrustedPackage }
      digest = String(hash.dropFirst(7))
      size = Int64(bytes)
      address = url
      layout = .zipExecutable(name + "/bin/gh")
    default: throw ArrivalFailure.unavailable
    }
    guard arrivalHash(digest), manifest.verification.sha256 == nil || manifest.verification.sha256 == digest,
      manifest.executableNames.contains(manifest.toolId) else { throw ArrivalFailure.untrustedPackage }
    return .init(package: .init(source: manifest.source, package: packageName, version: version, sha256: digest,
      artifactId: "official/" + manifest.toolId + "/" + platform + "/" + version + "/" + digest),
      url: address, bytes: size, executableName: manifest.toolId, layout: layout)
  }
  private nonisolated static func downloadArrivalOfficial(_ url: URL, to target: URL) async throws {
    guard arrivalOfficialURL(url) else { throw ArrivalFailure.untrustedPackage }
    let session = arrivalNetwork()
    defer { session.invalidateAndCancel() }
    let (file, response) = try await session.download(from: url)
    defer { try? FileManager.default.removeItem(at: file) }
    try Task.checkCancellation()
    guard let response = response as? HTTPURLResponse, response.statusCode == 200,
      response.url.map(ArrivalRedirects.allowed) == true else { throw ArrivalFailure.unavailable }
    try arrivalNoLinks(target.deletingLastPathComponent())
    try FileManager.default.copyItem(at: file, to: target)
    guard chmod(target.path, 0o600) == 0 else { throw ArrivalFailure.integrity }
  }
  private final class ArrivalBinarySink: @unchecked Sendable {
    private let lock = NSLock()
    private let fd: Int32
    private var failed = false
    init(file: URL) throws {
      fd = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o700)
      guard fd >= 0 else { throw ArrivalFailure.destination }
    }
    deinit { close(fd) }
    func append(_ bytes: Data) {
      lock.withLock {
        guard !failed else { return }
        bytes.withUnsafeBytes { buffer in
          guard let base = buffer.baseAddress else { return }
          var offset = 0
          while offset < buffer.count {
            let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { failed = true; return }
            offset += count
          }
        }
      }
    }
    func finish() throws {
      try lock.withLock {
        guard !failed, fsync(fd) == 0 else { throw ArrivalFailure.integrity }
      }
    }
  }
  private final class ArrivalExtraction: @unchecked Sendable {
    private let lock = NSLock()
    private var child: NativeChild?
    private var cancelled = false
    func install(_ value: NativeChild) {
      lock.withLock {
        child = value
        if cancelled { value.endAfter(.milliseconds(1), grace: .seconds(1)) }
      }
    }
    func cancel() {
      lock.withLock {
        cancelled = true
        child?.endAfter(.milliseconds(1), grace: .seconds(1))
      }
    }
  }
  private nonisolated static func unpackArrivalOfficial(_ official: ArrivalOfficialPackage, from package: URL, to target: URL) async throws {
    let physical = try arrivalDigest(package)
    guard physical.sha256 == official.package.sha256, physical.bytes == official.bytes else { throw ArrivalFailure.integrity }
    try Task.checkCancellation()
    switch official.layout {
    case .executable:
      try FileManager.default.copyItem(at: package, to: target)
    case .nodePackage, .nodeRuntime:
      throw ArrivalFailure.unavailable
    case .tarExecutable(let member), .zipExecutable(let member):
      let zip: Bool
      if case .zipExecutable = official.layout { zip = true } else { zip = false }
      guard zip ? (official.executableName == "gh" && arrivalRelative(member)) : arrivalLeaf(member) else {
        throw ArrivalFailure.untrustedPackage
      }
      let sink = try ArrivalBinarySink(file: target)
      let extraction = ArrivalExtraction()
      let ok = try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
          DispatchQueue.global(qos: .utility).async {
            do {
              // stdout only: an archive path, hard link or symlink is never
              // extracted into a filesystem tree, even for a signed package.
              let child = try NativeChild.start(.init("/usr/bin/tar", [zip ? "-xOf" : "-xOzf", package.path, "--", member],
                environment: ["PATH": "/usr/bin:/bin", "LC_ALL": "C"], cwd: target.deletingLastPathComponent().path, errors: .discard),
                output: { sink.append($0) })
              child.endAfter(.seconds(120), grace: .seconds(1))
              extraction.install(child)
              let end = child.waitUntilExit()
              continuation.resume(returning: !end.timedOut && end.code == 0)
            } catch { continuation.resume(throwing: error) }
          }
        }
      } onCancel: { extraction.cancel() }
      try Task.checkCancellation()
      guard ok else { throw ArrivalFailure.integrity }
      try sink.finish()
    }
    guard chmod(target.path, 0o700) == 0 else { throw ArrivalFailure.integrity }
    let handle = try FileHandle(forReadingFrom: target)
    defer { try? handle.close() }
    let magic = try handle.read(upToCount: 4) ?? Data()
    guard [Data([0xcf, 0xfa, 0xed, 0xfe]), Data([0xce, 0xfa, 0xed, 0xfe]),
      Data([0xca, 0xfe, 0xba, 0xbe]), Data([0xca, 0xfe, 0xba, 0xbf])].contains(magic) else {
      throw ArrivalFailure.integrity
    }
  }
  private nonisolated static func probeArrivalVersion(_ executable: URL, tool: String, scratch: URL) async throws -> String? {
    func quote(_ value: String) -> String {
      "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    try arrivalNoLinks(scratch)
    _ = try arrivalDigest(executable)
    let policy = "(version 1)(deny default)(allow process-exec)(allow process-fork)(allow file-read*)(allow sysctl-read)(allow mach-lookup)(allow file-write* (subpath " + quote(scratch.path) + "))"
    let result = await BackendAIToolInstallProcessRunner().run(["/usr/bin/sandbox-exec", "-p", policy, executable.path, "--version"],
      environment: ["HOME": scratch.path, "PATH": "/usr/bin:/bin", "TERM": "dumb", "LC_ALL": "C", "DISABLE_AUTOUPDATER": "1"],
      cwd: scratch.path, timeoutMilliseconds: 10_000, line: { _ in })
    try Task.checkCancellation()
    guard result.ok else { return nil }
    let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    let pattern = tool == "gh" ? #"^gh version ([0-9]+\.[0-9]+\.[0-9]+)(?: \([^\n]*\))?(?:\n[^\n]*)?$"#
      : tool == "claude" ? #"^([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?)(?: \(Claude Code\))?$"#
      : #"^codex-cli ([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?)$"#
    let regex = try NSRegularExpression(pattern: pattern)
    guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
      let range = Range(match.range(at: 1), in: text) else { return nil }
    return String(text[range])
  }
}

extension BackendAIToolInstaller {
  public struct ArrivalNodePackage: Codable, Equatable, Sendable {
    public let runtimeURL: URL
    public let runtimeSHA256: String
    public let runtimeBytes: Int64
    public let runtimeVersion: String
    public let integrity: String
    public let bin: String
    public init(runtimeURL: URL, runtimeSHA256: String, runtimeBytes: Int64,
      runtimeVersion: String, integrity: String, bin: String) {
      self.runtimeURL = runtimeURL
      self.runtimeSHA256 = runtimeSHA256
      self.runtimeBytes = runtimeBytes
      self.runtimeVersion = runtimeVersion
      self.integrity = integrity
      self.bin = bin
    }
  }

  /// Public metadata only. No account, provider home, credentials or login-shell
  /// package manager participates in official resolution.
  public struct ArrivalMetadataIO: Sendable {
    public let json: @Sendable (URL) async throws -> NativeRPCValue
    public let text: @Sendable (URL) async throws -> String
    public let download: @Sendable (URL, URL) async throws -> Void
    public init(json: @escaping @Sendable (URL) async throws -> NativeRPCValue,
      text: @escaping @Sendable (URL) async throws -> String,
      download: @escaping @Sendable (URL, URL) async throws -> Void) {
      self.json = json
      self.text = text
      self.download = download
    }
    public static let official = Self(json: BackendAIToolInstaller.arrivalMetadata,
      text: BackendAIToolInstaller.arrivalMetadataText, download: BackendAIToolInstaller.downloadArrivalOfficial)
  }

  private struct ArrivalResolutionJob: Sendable {
    let id: UUID
    let task: Task<ArrivalOfficialPackage, Error>
  }
  private struct ArrivalObserver: Sendable {
    let binding: UUID
    let continuation: AsyncStream<BackendArrivalW4AI.Event>.Continuation
  }
  private struct ArrivalBinding: Sendable {
    let ownership: ArrivalOwnership
    let io: ArrivalIO
  }
  private struct ArrivalApproval: Sendable {
    let binding: UUID
    let request: BackendArrivalPrograms.Request
    let rpc: NativeRPCContext?
  }
  private struct ArrivalDrain: Sendable {
    let binding: UUID
    let cancel: @Sendable () -> Void
    let wait: @Sendable () async -> Void
  }

  private func arrivalApprovedRPC(_ request: BackendArrivalPrograms.Request) -> NativeRPCContext? {
    arrivalApprovals[request.operationId]?.rpc
  }

  private func arrivalRunStaged(_ request: BackendArrivalPrograms.Request, artifact: BackendArrivalPrograms.Artifact,
    ownership: ArrivalOwnership, io: ArrivalIO) async throws -> BackendArrivalPrograms.Observation {
    // A detached adapter no longer has a trusted package owner. Distinguish
    // that from a live owner's forged or mismatching artifact.
    guard arrivalBindings[ownership.id] != nil else { throw ArrivalFailure.untrustedPackage }
    guard let stage = arrivalStages[artifact.reference], stage.binding == ownership.id,
      stage.request == request, stage.official.package == request.package,
      artifact.sha256 == request.package.sha256 else { throw ArrivalFailure.integrity }
    return try await arrivalRunTracked(request, artifact: artifact,
      rpc: arrivalApprovedRPC(request), binding: .init(ownership: ownership, io: io))
  }
  private func arrivalAuthorize(_ request: BackendArrivalPrograms.Request, rpc: NativeRPCContext?,
    ownership: ArrivalOwnership) async throws -> Bool {
    try await ownership.authority.check()
    guard arrivalBindings[ownership.id] != nil else { throw ArrivalFailure.unavailable }
    let allowed = try await ownership.authorize(request, rpc)
    try await ownership.authority.check()
    if allowed {
      arrivalApprovals[request.operationId] = .init(binding: ownership.id, request: request, rpc: rpc)
    } else { arrivalApprovals[request.operationId] = nil }
    return allowed
  }

  private func arrivalStageTracked(_ request: BackendArrivalPrograms.Request, ownership: ArrivalOwnership,
    io: ArrivalIO) async throws -> BackendArrivalPrograms.Artifact {
    guard arrivalBindings[ownership.id] != nil else { throw ArrivalFailure.unavailable }
    let id = UUID()
    let task = Task { try await self.arrivalStage(request, ownership: ownership, io: io) }
    arrivalDrains[id] = .init(binding: ownership.id, cancel: { task.cancel() }, wait: { _ = await task.result })
    defer { arrivalDrains[id] = nil }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
  }

  private func arrivalObserveTracked(_ request: BackendArrivalPrograms.Request, ownership: ArrivalOwnership,
    io: ArrivalIO) async throws -> BackendArrivalPrograms.Observation? {
    guard arrivalBindings[ownership.id] != nil else { throw ArrivalFailure.unavailable }
    let id = UUID()
    let task = Task { try await self.arrivalObserve(request, ownership: ownership, io: io) }
    arrivalDrains[id] = .init(binding: ownership.id, cancel: { task.cancel() }, wait: { _ = await task.result })
    defer { arrivalDrains[id] = nil }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
  }

  /// G48: only the already-bound real installer may consume its staged artifact.
  /// Original RPC remains with its request; a direct caller still goes through
  /// the existing authorization and OS-consent owners.
  public func arrivalInstall(_ request: BackendArrivalPrograms.Request,
    artifact: BackendArrivalPrograms.Artifact, rpc: NativeRPCContext?) async throws -> BackendArrivalPrograms.Observation {
    let binding: ArrivalBinding
    if let stage = arrivalStages[artifact.reference], let retained = arrivalBindings[stage.binding] {
      guard stage.request == request, stage.official.package == request.package else { throw ArrivalFailure.integrity }
      binding = retained
    } else {
      // G49 may supply its own opaque artifact. Its true helper owner, rather
      // than a path guessed from an RPC or manifest, verifies that artifact.
      guard case .helper = request.destination, !BackendAIToolInstallPlan.tools.contains(request.manifest.toolId),
        let authority = BackendArrivalW4AI.mutationAuthority else {
        throw ArrivalFailure.integrity
      }
      let candidates = arrivalBindings.values.filter {
        $0.ownership.authority.lifetime === authority.lifetime && $0.ownership.authority.subject == authority.subject
      }
      guard candidates.count == 1, let retained = candidates.first else { throw ArrivalFailure.unavailable }
      binding = retained
    }
    return try await arrivalRunTracked(request, artifact: artifact, rpc: rpc, binding: binding, admission: true)
  }

  private func arrivalAdmitAndExecute(_ request: BackendArrivalPrograms.Request, artifact: BackendArrivalPrograms.Artifact,
    rpc: NativeRPCContext?, binding: ArrivalBinding) async throws -> BackendArrivalPrograms.Observation {
    let ownership = binding.ownership
    try await ownership.authority.check()
    try BackendArrivalPrograms.validate(request.manifest)
    guard artifact.sha256 == request.package.sha256, Self.arrivalHash(artifact.sha256),
      request.package.source == request.manifest.source,
      request.package.package == (request.manifest.platformPackages[request.platform] ?? request.manifest.package),
      request.manifest.version == nil || request.manifest.version == request.package.version,
      request.manifest.verification.sha256 == nil || request.manifest.verification.sha256 == artifact.sha256,
      Self.arrivalExactVersion(request.package.version), !artifact.reference.isEmpty else { throw ArrivalFailure.integrity }
    let approved = arrivalApprovals[request.operationId]
    if approved?.binding != ownership.id || approved?.request != request || !Self.arrivalSameRPC(approved?.rpc, rpc) {
      guard try await arrivalAuthorize(request, rpc: rpc, ownership: ownership) else { throw ArrivalFailure.approval }
    }
    if request.manifest.requiresOSConsent {
      guard try await ownership.consent(request) == .satisfied else { throw ArrivalFailure.osConsent }
    }
    guard try await ownership.disposition(request.manifest) == .required else { throw ArrivalFailure.changed }
    try await ownership.authority.check()
    return try await arrivalExecute(request, artifact: artifact, rpc: rpc, binding: binding)
  }

  private func arrivalRunTracked(_ request: BackendArrivalPrograms.Request, artifact: BackendArrivalPrograms.Artifact,
    rpc: NativeRPCContext?, binding: ArrivalBinding, admission: Bool = false) async throws -> BackendArrivalPrograms.Observation {
    let ownership = binding.ownership
    try ownership.authority.checkSynchronous()
    guard arrivalBindings[ownership.id] != nil else { throw ArrivalFailure.unavailable }
    let id = UUID()
    let task = Task {
      if admission { return try await self.arrivalAdmitAndExecute(request, artifact: artifact, rpc: rpc, binding: binding) }
      return try await self.arrivalExecute(request, artifact: artifact, rpc: rpc, binding: binding)
    }
    arrivalDrains[id] = .init(binding: ownership.id, cancel: { task.cancel() }, wait: { _ = await task.result })
    defer { arrivalDrains[id] = nil; arrivalApprovals[request.operationId] = nil }
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
  }

  private func arrivalExecute(_ request: BackendArrivalPrograms.Request, artifact: BackendArrivalPrograms.Artifact,
    rpc: NativeRPCContext?, binding: ArrivalBinding) async throws -> BackendArrivalPrograms.Observation {
    let ownership = binding.ownership
    let observation: BackendArrivalPrograms.Observation
    do {
      switch request.destination {
      case .appOwned:
        _ = try await Self.$arrivalInstallRPC.withValue(rpc) {
          try await arrivalInstall(request, artifact: artifact, ownership: ownership, io: binding.io)
        }
        guard let found = try await arrivalObserve(request, ownership: ownership, io: binding.io) else {
          throw ArrivalFailure.integrity
        }
        observation = found
      case .helper:
        observation = try await ownership.authority.call {
          try await Self.$arrivalInstallRPC.withValue(rpc) {
            try await binding.io.helper(request, artifact, rpc, ownership.authority.lifetime)
          }
        }
      }
      try await ownership.authority.check()
      guard observation.packageVerified, observation.executableVerified,
        observation.version == request.package.version, observation.packageSHA256 == request.package.sha256,
        request.manifest.executableNames.contains(observation.executableName),
        FileManager.default.isExecutableFile(atPath: observation.executable.path),
        try Self.arrivalDigest(observation.executable).bytes > 0 else { throw ArrivalFailure.integrity }
      try arrivalReleaseStage(artifact.reference, binding: ownership.id)
      return observation
    } catch {
      try arrivalReleaseStage(artifact.reference, binding: ownership.id)
      throw error
    }
  }
  private func arrivalReleaseStage(_ reference: String, binding: UUID) throws {
    guard let stage = arrivalStages[reference], stage.binding == binding else { return }
    try FileManager.default.removeItem(at: stage.directory)
    arrivalStages[reference] = nil
  }

  private nonisolated static func arrivalSameRPC(_ left: NativeRPCContext?, _ right: NativeRPCContext?) -> Bool {
    switch (left, right) {
    case (nil, nil): return true
    case (.some(let left), .some(let right)):
      return left.caller == right.caller && left.ownerID == right.ownerID && left.requestID == right.requestID
        && left.origin == right.origin && left.capabilities == right.capabilities
    default: return false
    }
  }
  private nonisolated static func arrivalURL(_ text: String) throws -> URL {
    guard let url = URL(string: text) else { throw ArrivalFailure.untrustedPackage }
    return url
  }
  private nonisolated static func arrivalExactVersion(_ value: String) -> Bool {
    value.range(of: #"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-[0-9A-Za-z.-]+)?$"#,
      options: .regularExpression) != nil
  }
  private nonisolated static func arrivalVendorVersion(_ manifest: BackendArrivalPrograms.Manifest,
    metadata: ArrivalMetadataIO) async throws -> String {
    if let version = manifest.version {
      guard arrivalExactVersion(version) else { throw ArrivalFailure.untrustedPackage }
      return version
    }
    let value: String
    switch manifest.toolId {
    case "claude":
      value = try await metadata.text(arrivalURL("https://downloads.claude.ai/claude-code-releases/latest"))
        .trimmingCharacters(in: .whitespacesAndNewlines)
    case "codex":
      let answer = try await metadata.json(arrivalURL("https://api.github.com/repos/openai/codex/releases/latest"))
      guard answer["draft"].bool == false, answer["prerelease"].bool == false,
        let tag = answer["tag_name"].string, tag.hasPrefix("rust-v") else { throw ArrivalFailure.untrustedPackage }
      value = String(tag.dropFirst(6))
    case "node":
      let releases = try await metadata.json(arrivalURL("https://nodejs.org/dist/index.json"))
      guard let release = releases.elements?.first(where: { $0["lts"].string != nil }),
        let tag = release["version"].string, tag.hasPrefix("v") else { throw ArrivalFailure.untrustedPackage }
      value = String(tag.dropFirst())
    case "gh":
      let answer = try await metadata.json(arrivalURL("https://api.github.com/repos/cli/cli/releases/latest"))
      guard answer["draft"].bool == false, answer["prerelease"].bool == false,
        let tag = answer["tag_name"].string, tag.hasPrefix("v") else { throw ArrivalFailure.untrustedPackage }
      value = String(tag.dropFirst())
    default: throw ArrivalFailure.unavailable
    }
    guard arrivalExactVersion(value) else { throw ArrivalFailure.untrustedPackage }
    return value
  }

  private nonisolated static func arrivalMetadataText(_ url: URL) async throws -> String {
    guard ArrivalRedirects.allowed(url) else { throw ArrivalFailure.untrustedPackage }
    let session = arrivalNetwork()
    defer { session.invalidateAndCancel() }
    let (file, response) = try await session.download(from: url)
    defer { try? FileManager.default.removeItem(at: file) }
    guard let response = response as? HTTPURLResponse, response.statusCode == 200,
      response.url.map(ArrivalRedirects.allowed) == true else { throw ArrivalFailure.unavailable }
    let bytes = try Data(contentsOf: file)
    guard let text = String(data: bytes, encoding: .utf8) else { throw ArrivalFailure.untrustedPackage }
    return text
  }
  private nonisolated static func arrivalRegistryURL(_ name: String, version: String) throws -> URL {
    guard name.range(of: #"^(?:@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*$"#, options: .regularExpression) != nil,
      version == "latest" || arrivalExactVersion(version),
      let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
      let url = URL(string: "https://registry.npmjs.org/" + encoded + "/" + version) else {
      throw ArrivalFailure.untrustedPackage
    }
    return url
  }
  private nonisolated static func arrivalSRI(_ file: URL, integrity: String) throws {
    let tokens = integrity.split(separator: " ").map(String.init)
    guard let token = tokens.first(where: { $0.hasPrefix("sha512-") }),
      let expected = Data(base64Encoded: String(token.dropFirst(7))), expected.count == 64 else {
      throw ArrivalFailure.untrustedPackage
    }
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw ArrivalFailure.integrity }
    defer { close(fd) }
    var before = stat(), after = stat(), hash = SHA512(), buffer = [UInt8](repeating: 0, count: 256 * 1024)
    guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG else { throw ArrivalFailure.integrity }
    var size: Int64 = 0
    while true {
      try Task.checkCancellation()
      let count = read(fd, &buffer, buffer.count)
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { throw ArrivalFailure.integrity }
      if count == 0 { break }
      hash.update(data: Data(buffer.prefix(count)))
      size += Int64(count)
    }
    guard fstat(fd, &after) == 0, before.st_size == size, after.st_size == size,
      before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
      before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
      Data(hash.finalize()) == expected else { throw ArrivalFailure.integrity }
  }

  /// Gemini's supported Homebrew source is the official formula's npm source
  /// recipe plus its declared Node dependency, relocated into the app root. No
  /// global Cellar, bottle relocation, login npm or unversioned install is used.
  public nonisolated static func resolveArrivalNodePackage(_ manifest: BackendArrivalPrograms.Manifest,
    platform: String, metadata: ArrivalMetadataIO = .official) async throws -> ArrivalOfficialPackage {
    try BackendArrivalPrograms.validate(manifest)
    guard manifest.toolId == "gemini", ["macos-arm64", "macos-x86_64"].contains(platform),
      manifest.executableNames.contains("gemini"), manifest.source != .winget else { throw ArrivalFailure.unavailable }
    let name = manifest.platformPackages[platform] ?? manifest.package
    var formulaHash: String?
    let version: String
    switch manifest.source {
    case .brew:
      guard name == "gemini-cli" else { throw ArrivalFailure.untrustedPackage }
      let formula = try await metadata.json(arrivalURL("https://formulae.brew.sh/api/formula/gemini-cli.json"))
      guard formula["name"].string == "gemini-cli", formula["tap"].string == "homebrew/core",
        formula["disabled"].bool == false, let stable = formula["versions"]["stable"].string,
        arrivalExactVersion(stable), manifest.version == nil || manifest.version.map(arrivalExactVersion) == true,
        formula["dependencies"].elements?.compactMap(\.string) == ["node"],
        (formula["patches"].fields?.isEmpty == true || formula["patches"].elements?.isEmpty == true),
        formula["post_install_defined"].bool == false,
        let checksum = formula["urls"]["stable"]["checksum"].string,
        formula["urls"]["stable"]["url"].string == "https://registry.npmjs.org/@google/gemini-cli/-/gemini-cli-" + stable + ".tgz",
        arrivalHash(checksum) else { throw ArrivalFailure.unavailable }
      version = manifest.version ?? stable
      // A travelled current version remains exact when Homebrew's stable moves.
      // Google remains the official authority for that versioned npm artifact.
      formulaHash = version == stable ? checksum : nil
    case .npm, .vendor:
      let permitted = manifest.source == .npm ? ["@google/gemini-cli"] : ["gemini", "gemini-cli", "@google/gemini-cli"]
      guard permitted.contains(name) else { throw ArrivalFailure.untrustedPackage }
      if let exact = manifest.version {
        guard arrivalExactVersion(exact) else { throw ArrivalFailure.untrustedPackage }
        version = exact
      } else {
        let channel = try await metadata.json(arrivalRegistryURL("@google/gemini-cli", version: "latest"))
        guard channel["name"].string == "@google/gemini-cli", let exact = channel["version"].string,
          arrivalExactVersion(exact) else { throw ArrivalFailure.untrustedPackage }
        version = exact
      }
    case .winget: throw ArrivalFailure.unavailable
    }
    let package = try await metadata.json(arrivalRegistryURL("@google/gemini-cli", version: version))
    guard package["name"].string == "@google/gemini-cli", package["version"].string == version,
      let integrity = package["dist"]["integrity"].string,
      let address = package["dist"]["tarball"].string, let url = URL(string: address),
      url.absoluteString == "https://registry.npmjs.org/@google/gemini-cli/-/gemini-cli-" + version + ".tgz",
      let bin = package["bin"]["gemini"].string, arrivalRelative(bin) else { throw ArrivalFailure.untrustedPackage }
    let releases = try await metadata.json(arrivalURL("https://nodejs.org/dist/index.json"))
    let architecture = platform == "macos-arm64" ? "arm64" : "x64"
    guard let runtime = releases.elements?.first(where: {
      $0["lts"].string != nil && $0["files"].elements?.contains(.string("osx-" + architecture + "-tar")) == true
    }), let runtimeVersion = runtime["version"].string, runtimeVersion.hasPrefix("v"),
      arrivalExactVersion(String(runtimeVersion.dropFirst())) else { throw ArrivalFailure.unavailable }
    let runtimeName = "node-" + runtimeVersion + "-darwin-" + architecture + ".tar.gz"
    guard let base = URL(string: "https://nodejs.org/dist/" + runtimeVersion + "/") else { throw ArrivalFailure.untrustedPackage }
    let sums = try await metadata.text(base.appendingPathComponent("SHASUMS256.txt"))
    let matching = sums.split(whereSeparator: \.isNewline).compactMap { row -> String? in
      let fields = row.split(whereSeparator: \.isWhitespace)
      return fields.count == 2 && fields[1] == runtimeName ? String(fields[0]) : nil
    }
    guard matching.count == 1, let runtimeHash = matching.first, arrivalHash(runtimeHash) else { throw ArrivalFailure.untrustedPackage }
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-resolution-" + UUID().uuidString)
      .resolvingSymlinksInPath()
    try arrivalMakeDirectory(scratch)
    do {
      let file = scratch.appendingPathComponent("package")
      let node = scratch.appendingPathComponent("runtime")
      try await metadata.download(url, file)
      try arrivalSRI(file, integrity: integrity)
      let physical = try arrivalDigest(file)
      guard physical.bytes > 0, formulaHash == nil || formulaHash == physical.sha256,
        manifest.verification.sha256 == nil || manifest.verification.sha256 == physical.sha256 else { throw ArrivalFailure.integrity }
      let runtimeURL = base.appendingPathComponent(runtimeName)
      try await metadata.download(runtimeURL, node)
      let runtimePhysical = try arrivalDigest(node)
      guard runtimePhysical.sha256 == runtimeHash, runtimePhysical.bytes > 0 else { throw ArrivalFailure.integrity }
      let descriptor = ArrivalNodePackage(runtimeURL: runtimeURL, runtimeSHA256: runtimeHash,
        runtimeBytes: runtimePhysical.bytes, runtimeVersion: String(runtimeVersion.dropFirst()), integrity: integrity, bin: bin)
      let result = ArrivalOfficialPackage(package: .init(source: manifest.source, package: name, version: version,
        sha256: physical.sha256, artifactId: "official/gemini/" + platform + "/" + version + "/" + physical.sha256 + "/node/" + runtimeHash),
        url: url, bytes: physical.bytes, executableName: "gemini", layout: .nodePackage(descriptor))
      try FileManager.default.removeItem(at: scratch)
      return result
    } catch {
      try FileManager.default.removeItem(at: scratch)
      throw error
    }
  }
  private nonisolated static func arrivalRelative(_ path: String) -> Bool {
    !path.isEmpty && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { arrivalLeaf(String($0)) }
  }
}

extension BackendAIToolInstaller {
  /// Available to the real owner's final synchronous grant check. It is caller
  /// context, never proof that the owner's reservation has been acquired.
  @TaskLocal public static var arrivalInstallRPC: NativeRPCContext?

  private struct ArrivalNpmLock: Codable, Sendable {
    struct Item: Codable, Sendable {
      var name: String?
      var version: String?
      var resolved: String?
      var integrity: String?
      var link: Bool?
    }
    let lockfileVersion: Int
    let packages: [String: Item]
  }
  private struct ArrivalDependency: Codable, Equatable, Sendable {
    let path: String
    let name: String
    let version: String
    let url: URL
    let integrity: String
    let sha256: String
    let bytes: Int64
  }
  private struct ArrivalPortableEvidence: Codable, Equatable, Sendable {
    let runtime: ArrivalNodePackage
    let lockSHA256: String
    let dependencies: [ArrivalDependency]
  }

  private func arrivalInstallNode(_ request: BackendArrivalPrograms.Request, artifact: BackendArrivalPrograms.Artifact,
    stage: ArrivalStage, node: ArrivalNodePackage?, destination: URL, expected: String?,
    ownership: ArrivalOwnership, io: ArrivalIO) async throws -> BackendArrivalPrograms.InstallResult {
    let tree = stage.directory.appendingPathComponent("tree", isDirectory: true)
    if let node {
      try await Self.arrivalPrepareNode(request, official: stage.official, node: node,
        package: stage.file, tree: tree, seed: nil, io: io)
    } else {
      try await Self.arrivalPrepareRuntime(request, official: stage.official, package: stage.file, tree: tree, io: io)
    }
    try await ownership.authority.check()
    let treeHash = try Self.arrivalTreeDigest(tree)
    let executable = tree.appendingPathComponent(request.manifest.toolId)
    let executableHash = try Self.arrivalDigest(executable)
    guard try await Self.arrivalPortableVersion(tree: tree, node: node, io: io) == request.package.version else {
      throw ArrivalFailure.version
    }
    try await ownership.authority.check()
    guard try await ownership.disposition(request.manifest) == .required else { throw ArrivalFailure.changed }
    let receipt = ArrivalReceipt(tool: request.manifest.toolId, version: request.package.version, platform: request.platform,
      packageSHA256: request.package.sha256, executableSHA256: executableHash.sha256, portableTreeSHA256: treeHash)
    try ownership.withOwnerMutation(request) {
      try ownership.authority.withMutation {
        try Self.arrivalWithDestinationLock(destination) { directory in
          guard try Self.arrivalLinkRevision(destination.appendingPathComponent(request.manifest.toolId)) == expected,
            try Self.arrivalTreeDigest(tree) == treeHash,
            try Self.arrivalDigest(stage.file).sha256 == request.package.sha256 else { throw ArrivalFailure.changed }
          try Self.arrivalActivateTree(tree, receipt: receipt, destinationFD: directory,
            versionID: Self.arrivalVersionIdentity(stage.official))
        }
      }
    }
    guard let observation = try await arrivalObserve(request, ownership: ownership, io: io),
      observation.packageVerified, observation.executableVerified else { throw ArrivalFailure.integrity }
    await dependencies.resetCaches()
    return .completed
  }

  private func arrivalObserveNode(_ request: BackendArrivalPrograms.Request, official: ArrivalOfficialPackage,
    node: ArrivalNodePackage?, root: URL, active: URL, expected: String,
    ownership: ArrivalOwnership, io: ArrivalIO) async throws -> BackendArrivalPrograms.Observation {
    let receipt = try JSONDecoder().decode(ArrivalReceipt.self, from: Data(contentsOf: root.appendingPathComponent("receipt.json")))
    guard receipt.tool == request.manifest.toolId, receipt.platform == request.platform,
      receipt.version == request.package.version, receipt.packageSHA256 == request.package.sha256,
      let treeHash = receipt.portableTreeSHA256, Self.arrivalHash(treeHash),
      try Self.arrivalTreeDigest(root) == treeHash,
      try Self.arrivalDigest(root.appendingPathComponent("package")).sha256 == request.package.sha256,
      try Self.arrivalDigest(root.appendingPathComponent(request.manifest.toolId)).sha256 == receipt.executableSHA256 else {
      throw ArrivalFailure.integrity
    }
    let check = dependencies.scratch.appendingPathComponent("arrival-node-observe-" + UUID().uuidString, isDirectory: true)
    try Self.arrivalMakeDirectory(check)
    do {
      // Rebuild from the retained official archives and exact lock, offline.
      // A forged receipt or a runnable that merely prints the version cannot
      // replace independently derived runtime/dependency/executable bytes.
      let derived = check.appendingPathComponent("tree", isDirectory: true)
      if let node {
        try await Self.arrivalPrepareNode(request, official: official, node: node,
          package: root.appendingPathComponent("package"), tree: derived, seed: root, io: io)
      } else {
        try await Self.arrivalPrepareRuntime(request, official: official,
          package: root.appendingPathComponent("package"), tree: derived, io: io)
      }
      try await ownership.authority.check()
      guard try Self.arrivalTreeDigest(derived) == treeHash,
        try await Self.arrivalPortableVersion(tree: root, node: node, io: io) == request.package.version else {
        throw ArrivalFailure.integrity
      }
      try await ownership.authority.check()
      guard try Self.arrivalTreeDigest(root) == treeHash, try Self.arrivalLinkRevision(active) == expected else {
        throw ArrivalFailure.changed
      }
      try FileManager.default.removeItem(at: check)
      return .init(version: request.package.version, packageSHA256: request.package.sha256,
        executableName: request.manifest.toolId, executable: root.appendingPathComponent(request.manifest.toolId),
        packageVerified: true, executableVerified: true)
    } catch {
      try FileManager.default.removeItem(at: check)
      throw error
    }
  }

  /// The official Node archive already contains npm/npx. Reuse the same portable-tree hashing,
  /// offline readback and atomic activation as Gemini instead of depending on a global npm.
  private nonisolated static func arrivalPrepareRuntime(_ request: BackendArrivalPrograms.Request,
    official: ArrivalOfficialPackage, package: URL, tree: URL, io: ArrivalIO) async throws {
    guard request.manifest.toolId == "node", case .nodeRuntime = official.layout else { throw ArrivalFailure.untrustedPackage }
    let physical = try arrivalDigest(package)
    guard physical.sha256 == official.package.sha256, physical.bytes == official.bytes else { throw ArrivalFailure.integrity }
    try arrivalMakeDirectory(tree)
    let runtime = tree.appendingPathComponent("runtime", isDirectory: true)
    try arrivalMakeDirectory(runtime)
    try FileManager.default.copyItem(at: package, to: tree.appendingPathComponent("package"))
    _ = try await arrivalNodeRun(["/usr/bin/tar", "-xzf", tree.appendingPathComponent("package").path, "--strip-components", "1", "-C", runtime.path],
      tree: tree, io: io, network: false, executable: "/usr/bin/tar")
    _ = try arrivalTreeDigest(runtime)
    let node = runtime.appendingPathComponent("bin/node")
    _ = try arrivalDigest(node)
    for helper in ["npm", "npx"] {
      guard FileManager.default.isExecutableFile(atPath: runtime.appendingPathComponent("bin/" + helper).path) else { throw ArrivalFailure.integrity }
    }
    try FileManager.default.copyItem(at: node, to: tree.appendingPathComponent("node"))
    guard try await arrivalPortableVersion(tree: tree, node: nil, io: io) == request.package.version else { throw ArrivalFailure.version }
  }
  private nonisolated static func arrivalPortableVersion(tree: URL, node: ArrivalNodePackage?, io: ArrivalIO) async throws -> String? {
    if let node { return try await arrivalNodeVersion(tree: tree, node: node, io: io) }
    let executable = tree.appendingPathComponent("node")
    let output = try await arrivalNodeRun([executable.path, "--version"], tree: tree, io: io, network: false, executable: executable.path, readOnly: true)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard output.hasPrefix("v") else { return nil }
    let version = String(output.dropFirst())
    return arrivalExactVersion(version) ? version : nil
  }

  private nonisolated static func arrivalPrepareNode(_ request: BackendArrivalPrograms.Request,
    official: ArrivalOfficialPackage, node: ArrivalNodePackage, package: URL, tree: URL, seed: URL?, io: ArrivalIO) async throws {
    try arrivalMakeDirectory(tree)
    let material = tree.appendingPathComponent("material", isDirectory: true)
    let runtime = tree.appendingPathComponent("runtime", isDirectory: true)
    let app = tree.appendingPathComponent("app", isDirectory: true)
    for directory in [material, runtime, app] { try arrivalMakeDirectory(directory) }
    let physical = try arrivalDigest(package)
    guard physical.sha256 == official.package.sha256, physical.bytes == official.bytes else { throw ArrivalFailure.integrity }
    try arrivalSRI(package, integrity: node.integrity)
    try FileManager.default.copyItem(at: package, to: tree.appendingPathComponent("package"))
    let archive = material.appendingPathComponent("node.tar.gz")
    if let seed {
      try FileManager.default.copyItem(at: seed.appendingPathComponent("material/node.tar.gz"), to: archive)
    } else { try await io.download(node.runtimeURL, archive) }
    let runtimeHash = try arrivalDigest(archive)
    guard runtimeHash.sha256 == node.runtimeSHA256, runtimeHash.bytes == node.runtimeBytes,
      arrivalExactVersion(node.runtimeVersion) else { throw ArrivalFailure.integrity }
    _ = try await arrivalNodeRun(["/usr/bin/tar", "-xzf", archive.path, "--strip-components", "1", "-C", runtime.path],
      tree: tree, io: io, network: false, executable: "/usr/bin/tar")
    // Links are permitted only when their resolved target stays in this one
    // verified runtime tree. npm/npx's shipped links therefore remain usable.
    _ = try arrivalTreeDigest(runtime)
    let nodeFile = runtime.appendingPathComponent("bin/node")
    _ = try arrivalDigest(nodeFile)
    let runtimeVersion = try await arrivalNodeRun([nodeFile.path, "--version"], tree: tree, io: io,
      network: false, executable: nodeFile.path)
    guard runtimeVersion.trimmingCharacters(in: .whitespacesAndNewlines) == "v" + node.runtimeVersion else { throw ArrivalFailure.version }
    let npm = runtime.appendingPathComponent("lib/node_modules/npm/bin/npm-cli.js")
    _ = try arrivalDigest(npm)
    let declaration = NativeRPCValue.object([.init("name", .string("arrival-gemini")), .init("private", .bool(true)),
      .init("version", .string("1.0.0")), .init("dependencies", .object([.init("@google/gemini-cli", .string(request.package.version))]))])
    try declaration.encodedJSON().write(to: app.appendingPathComponent("package.json"), options: .withoutOverwriting)
    let lockFile = app.appendingPathComponent("package-lock.json")
    let retained: ArrivalPortableEvidence?
    if let seed {
      retained = try JSONDecoder().decode(ArrivalPortableEvidence.self, from: Data(contentsOf: seed.appendingPathComponent("portable.json")))
      guard retained?.runtime == node else { throw ArrivalFailure.integrity }
      try FileManager.default.copyItem(at: seed.appendingPathComponent("app/package-lock.json"), to: lockFile)
    } else {
      retained = nil
      _ = try await arrivalNodeRun([nodeFile.path, npm.path, "install", "--package-lock-only", "--ignore-scripts",
        "--package-lock", "--registry=https://registry.npmjs.org/", "--prefix", app.path],
        tree: tree, io: io, network: true, executable: nodeFile.path)
    }
    let lock = try JSONDecoder().decode(ArrivalNpmLock.self, from: Data(contentsOf: lockFile))
    guard lock.lockfileVersion == 3, let root = lock.packages["node_modules/@google/gemini-cli"],
      root.version == request.package.version, root.integrity == node.integrity,
      root.resolved == official.url.absoluteString, lock.packages[""] != nil else { throw ArrivalFailure.integrity }
    var dependencies: [ArrivalDependency] = []
    for (path, item) in lock.packages.sorted(by: { $0.key < $1.key }) where !path.isEmpty {
      try Task.checkCancellation()
      guard arrivalRelative(path), path.hasPrefix("node_modules/"), item.link != true,
        let version = item.version, arrivalExactVersion(version),
        let address = item.resolved, let url = URL(string: address),
        url.host == "registry.npmjs.org", arrivalOfficialURL(url),
        let integrity = item.integrity else { throw ArrivalFailure.untrustedPackage }
      let pieces = path.components(separatedBy: "node_modules/")
      guard let installedName = pieces.last, !installedName.isEmpty else { throw ArrivalFailure.untrustedPackage }
      let name = item.name ?? installedName
      let digest: (sha256: String, bytes: Int64)
      let file: URL
      if let seed, let held = retained?.dependencies.first(where: { $0.path == path }) {
        guard held.version == version, held.url == url, held.integrity == integrity, held.name == name else { throw ArrivalFailure.integrity }
        file = material.appendingPathComponent(held.sha256 + ".tgz")
        if !FileManager.default.fileExists(atPath: file.path) {
          try FileManager.default.copyItem(at: seed.appendingPathComponent("material/" + held.sha256 + ".tgz"), to: file)
        }
        try arrivalSRI(file, integrity: integrity)
        digest = try arrivalDigest(file)
        guard digest.sha256 == held.sha256, digest.bytes == held.bytes else { throw ArrivalFailure.integrity }
      } else {
        guard seed == nil else { throw ArrivalFailure.integrity }
        let metadata = try await io.metadata.json(arrivalRegistryURL(name, version: version))
        guard metadata["name"].string == name, metadata["version"].string == version,
          metadata["dist"]["tarball"].string == address, metadata["dist"]["integrity"].string == integrity else {
          throw ArrivalFailure.untrustedPackage
        }
        let download = material.appendingPathComponent(UUID().uuidString + ".tgz")
        if path == "node_modules/@google/gemini-cli" {
          try FileManager.default.copyItem(at: package, to: download)
        } else { try await io.download(url, download) }
        try arrivalSRI(download, integrity: integrity)
        digest = try arrivalDigest(download)
        file = material.appendingPathComponent(digest.sha256 + ".tgz")
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: download) }
        else { try FileManager.default.moveItem(at: download, to: file) }
      }
      dependencies.append(.init(path: path, name: name, version: version, url: url, integrity: integrity,
        sha256: digest.sha256, bytes: digest.bytes))
      // All bytes are independently verified before npm may execute a package's
      // lifecycle script. The offline cache lives in this operation's sandbox.
      _ = try await arrivalNodeRun([nodeFile.path, npm.path, "cache", "add", file.path, "--offline"],
        tree: tree, io: io, network: false, executable: nodeFile.path)
    }
    let evidence = ArrivalPortableEvidence(runtime: node, lockSHA256: try arrivalDigest(lockFile).sha256, dependencies: dependencies)
    if let retained { guard evidence == retained else { throw ArrivalFailure.integrity } }
    // No unverified lifecycle code, git resolver, login config or arbitrary
    // binary can execute during the online lock-resolution step above.
    _ = try await arrivalNodeRun([nodeFile.path, npm.path, "ci", "--offline", "--engine-strict", "--prefix", app.path],
      tree: tree, io: io, network: false, executable: nil)
    for path in lock.packages.keys where !path.isEmpty {
      try arrivalPruneNativeBuild(app.appendingPathComponent(path, isDirectory: true))
    }
    if request.manifest.source == .brew {
      // Preserve the formula's native-credential rebuild for every installed
      // occurrence, including a dependency nested under an older CLI package.
      for dependency in dependencies where ["@github/keytar", "keytar"].contains(dependency.name) {
        let native = app.appendingPathComponent(dependency.path, isDirectory: true)
        guard FileManager.default.fileExists(atPath: native.appendingPathComponent("package.json").path) else { continue }
        try arrivalNoLinks(native)
        let prebuilds = native.appendingPathComponent("prebuilds")
        if FileManager.default.fileExists(atPath: prebuilds.path) { try FileManager.default.removeItem(at: prebuilds) }
        _ = try await arrivalNodeRun([nodeFile.path, npm.path, "run", "build", "--offline", "--prefix", native.path],
          tree: tree, io: io, network: false, executable: nil)
        try arrivalPruneNativeBuild(native)
      }
    }
    _ = try await arrivalNodeRun([nodeFile.path, npm.path, "ls", "--all", "--omit=dev", "--json", "--prefix", app.path],
      tree: tree, io: io, network: false, executable: nodeFile.path)
    guard try arrivalDigest(lockFile).sha256 == evidence.lockSHA256 else { throw ArrivalFailure.changed }
    let bin = app.appendingPathComponent("node_modules/@google/gemini-cli/" + node.bin)
    _ = try arrivalDigest(bin)
    let installed = try NativeRPCValue.parseJSON(Data(contentsOf: app.appendingPathComponent("node_modules/@google/gemini-cli/package.json")))
    guard installed["name"].string == "@google/gemini-cli", installed["version"].string == request.package.version,
      installed["bin"]["gemini"].string == node.bin else { throw ArrivalFailure.integrity }
    let wrapper = """
    #!/bin/sh
    SELF=$0
    while [ -L "$SELF" ]; do
      P=$(/usr/bin/dirname "$SELF") || exit 1
      L=$(/usr/bin/readlink "$SELF") || exit 1
      case "$L" in /*) SELF=$L ;; *) SELF=$P/$L ;; esac
    done
    ROOT=$(CDPATH= cd -P "$(/usr/bin/dirname "$SELF")" && pwd) || exit 1
    exec "$ROOT/runtime/bin/node" "$ROOT"/\(arrivalShellLiteral("app/node_modules/@google/gemini-cli/" + node.bin)) "$@"
    """ + "\n"
    try Data(wrapper.utf8).write(to: tree.appendingPathComponent("gemini"), options: .withoutOverwriting)
    guard chmod(tree.appendingPathComponent("gemini").path, 0o700) == 0 else { throw ArrivalFailure.destination }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(evidence).write(to: tree.appendingPathComponent("portable.json"), options: .withoutOverwriting)
    // Operation-local npm logs, timestamps and caches are not installed program
    // material. Every original archive and the exact dependency lock are retained.
    let cache = tree.appendingPathComponent(".npm")
    if FileManager.default.fileExists(atPath: cache.path) { try FileManager.default.removeItem(at: cache) }
    let home = tree.appendingPathComponent(".home")
    if FileManager.default.fileExists(atPath: home.path) { try FileManager.default.removeItem(at: home) }
    _ = try arrivalTreeDigest(tree)
  }

  private nonisolated static func arrivalShellLiteral(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
  }

  private nonisolated static func arrivalPruneNativeBuild(_ package: URL) throws {
    // These are node-gyp's generated build instructions and object caches, not
    // package source or runtime outputs. They embed the private staging path.
    let manager = FileManager.default
    guard manager.fileExists(atPath: package.appendingPathComponent("binding.gyp").path) else { return }
    try arrivalNoLinks(package)
    let build = package.appendingPathComponent("build", isDirectory: true)
    guard manager.fileExists(atPath: build.path) else { return }
    try arrivalNoLinks(build)
    for name in try manager.contentsOfDirectory(atPath: build.path) {
      if ["Makefile", "binding.Makefile", "config.gypi", "gyp-mac-tool"].contains(name) || name.hasSuffix(".target.mk") {
        try manager.removeItem(at: build.appendingPathComponent(name))
      }
    }
    for mode in ["Release", "Debug"] {
      let outputs = build.appendingPathComponent(mode, isDirectory: true)
      guard manager.fileExists(atPath: outputs.path) else { continue }
      try arrivalNoLinks(outputs)
      for name in ["obj", "obj.target", ".deps"] {
        let file = outputs.appendingPathComponent(name)
        if manager.fileExists(atPath: file.path) { try manager.removeItem(at: file) }
      }
    }
  }

  private nonisolated static func arrivalNodeVersion(tree: URL, node: ArrivalNodePackage, io: ArrivalIO) async throws -> String? {
    let executable = tree.appendingPathComponent("runtime/bin/node")
    let program = tree.appendingPathComponent("app/node_modules/@google/gemini-cli/" + node.bin)
    _ = try arrivalDigest(executable)
    _ = try arrivalDigest(program)
    let text = try await arrivalNodeRun([executable.path, program.path, "--version"], tree: tree,
      io: io, network: false, executable: executable.path, readOnly: true)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return geminiVersion(fromProbe: text)
  }

  nonisolated static func geminiVersion(fromProbe text: String) -> String? {
    // Gemini may print startup notices before --version. Accept one complete version line,
    // never a number embedded in a warning or an unverified package.json value.
    let versions = Set(text.components(separatedBy: .newlines).map {
      $0.trimmingCharacters(in: .whitespacesAndNewlines)
    }.filter(arrivalExactVersion))
    return versions.count == 1 ? versions.first : nil
  }

  private nonisolated static func arrivalSandboxQuote(_ value: String) -> String {
    "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
  }
  private nonisolated static func arrivalNodeRun(_ argv: [String], tree: URL, io: ArrivalIO,
    network: Bool, executable: String?, readOnly: Bool = false) async throws -> String {
    try Task.checkCancellation()
    try arrivalNoLinks(tree)
    let home = tree.appendingPathComponent(".home")
    if !readOnly { try arrivalMakeDirectory(home) }
    // Resolution allows only verified Node to execute. Lifecycle scripts run
    // only after archive verification, offline, inside this private write root.
    var policy = "(version 1)(deny default)(allow process-fork)(allow sysctl-read)"
    policy += "(allow mach-lookup (global-name \"com.apple.cfprefsd.daemon\") (global-name \"com.apple.cfprefsd.agent\"))"
    policy += "(allow file-read-metadata)(allow file-read-data (literal \"/\"))"
    for path in [tree.path, "/System", "/usr/lib", "/usr/share", "/usr/bin", "/bin", "/Library/Apple", "/Library/Developer", "/Applications/Xcode.app/Contents/Developer", "/private/etc", "/dev"] {
      policy += "(allow file-read* (subpath " + arrivalSandboxQuote(path) + "))"
    }
    if !readOnly {
      let writes = argv.first == "/usr/bin/tar" ? [tree.appendingPathComponent("runtime"), home]
        : [tree.appendingPathComponent("app"), tree.appendingPathComponent(".npm"), home]
      for directory in writes {
        policy += "(allow file-write* (subpath " + arrivalSandboxQuote(directory.path) + "))"
      }
    }
    policy += "(allow file-write* (literal \"/dev/null\"))"
    if network { policy += "(allow network-outbound)(allow system-socket)" }
    if let executable {
      // macOS ships tar as a sealed-system symlink to bsdtar. Seatbelt compares the
      // physical executable, so permitting only the alias prevents verified runtime extraction.
      let physical = executable == "/usr/bin/tar" ? URL(fileURLWithPath: executable).resolvingSymlinksInPath().path : executable
      policy += "(allow process-exec (literal " + arrivalSandboxQuote(physical) + "))"
    } else { policy += "(allow process-exec)" }
    let environment = ["HOME": home.path, "TMPDIR": home.path, "PATH": tree.appendingPathComponent("runtime/bin").path + ":/usr/bin:/bin",
      "TERM": "dumb", "LC_ALL": "C", "CI": "1", "NO_COLOR": "1", "npm_config_registry": "https://registry.npmjs.org/",
      // npm 11 refuses to load one file as both user and global config ("double-loading"). The global
      // file is a never-written name inside this operation's private home, so no outside config is read.
      "npm_config_userconfig": "/dev/null", "npm_config_globalconfig": home.appendingPathComponent("npmrc-global").path,
      "npm_config_cache": tree.appendingPathComponent(".npm").path,
      "npm_config_audit": "false", "npm_config_fund": "false", "npm_config_update_notifier": "false",
      "npm_config_nodedir": tree.appendingPathComponent("runtime").path,
      "npm_config_offline": network ? "false" : "true"]
    let result = await io.runner.run(["/usr/bin/sandbox-exec", "-p", policy] + argv,
      environment: environment, cwd: tree.path, timeoutMilliseconds: Self.installTimeout, line: { _ in })
    try Task.checkCancellation()
    guard result.ok else { throw ArrivalFailure.unavailable }
    return result.output
  }

  private nonisolated static func arrivalTreeDigest(_ root: URL) throws -> String {
    try arrivalNoLinks(root)
    var hash = SHA256()
    func walk(_ directory: URL, prefix: String) throws {
      let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
      for name in names {
        try Task.checkCancellation()
        guard arrivalLeaf(name) else { throw ArrivalFailure.destination }
        if prefix.isEmpty && name == "receipt.json" { continue }
        let path = prefix.isEmpty ? name : prefix + "/" + name
        let file = directory.appendingPathComponent(name)
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw ArrivalFailure.integrity }
        let identity: String
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
          identity = "d"
        case S_IFREG:
          let physical = try arrivalDigest(file)
          identity = "f/" + (info.st_mode & 0o111 == 0 ? "0" : "1") + "/" + String(physical.bytes) + "/" + physical.sha256
        case S_IFLNK:
          let link = try FileManager.default.destinationOfSymbolicLink(atPath: file.path)
          guard !link.hasPrefix("/"), !link.contains("\0"), !link.contains(where: \.isNewline),
            // Foundation can spell the same temporary folder /var or /private/var.
            // Compare physical system paths; links must still stay inside this runtime.
            ArrivalNativeSystemPath.path(file.resolvingSymlinksInPath().path)
              .hasPrefix(ArrivalNativeSystemPath.path(root.path) + "/"),
            FileManager.default.fileExists(atPath: file.resolvingSymlinksInPath().path) else { throw ArrivalFailure.destination }
          identity = "l/" + link
        default: throw ArrivalFailure.destination
        }
        hash.update(data: Data((String(path.utf8.count) + ":" + path + ":" + identity + "\n").utf8))
        if info.st_mode & S_IFMT == S_IFDIR { try walk(file, prefix: path) }
      }
    }
    try walk(root, prefix: "")
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
  private nonisolated static func arrivalCopyTree(_ source: URL, directory: Int32) throws {
    for name in try FileManager.default.contentsOfDirectory(atPath: source.path).sorted() {
      guard arrivalLeaf(name) else { throw ArrivalFailure.destination }
      let file = source.appendingPathComponent(name)
      var info = stat()
      guard lstat(file.path, &info) == 0 else { throw ArrivalFailure.integrity }
      switch info.st_mode & S_IFMT {
      case S_IFDIR:
        let child = try arrivalDirectoryAt(directory, name: name, create: true)
        defer { close(child) }
        try arrivalCopyTree(file, directory: child)
      case S_IFREG:
        try arrivalCopy(file, directory: directory, name: name, mode: info.st_mode & 0o111 == 0 ? 0o600 : 0o700)
      case S_IFLNK:
        let link = try FileManager.default.destinationOfSymbolicLink(atPath: file.path)
        guard symlinkat(link, directory, name) == 0 else { throw ArrivalFailure.destination }
      default: throw ArrivalFailure.destination
      }
    }
    guard fsync(directory) == 0 else { throw ArrivalFailure.integrity }
  }
  private nonisolated static func arrivalTreeDigestDescriptor(_ fd: Int32) throws -> String {
    var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard fcntl(fd, F_GETPATH, &path) == 0 else { throw ArrivalFailure.destination }
    let url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
    let reopened = try arrivalOpenDirectory(url)
    defer { close(reopened) }
    var expected = stat(), physical = stat()
    guard fstat(fd, &expected) == 0, fstat(reopened, &physical) == 0,
      expected.st_dev == physical.st_dev, expected.st_ino == physical.st_ino else { throw ArrivalFailure.changed }
    return try arrivalTreeDigest(url)
  }
  private nonisolated static func arrivalVersionIdentity(_ official: ArrivalOfficialPackage) -> String {
    guard case .nodePackage(let node) = official.layout else { return official.package.sha256 }
    // A runtime update cannot alias a retained tree for the same Gemini tarball.
    let bytes = Data((official.package.sha256 + "/" + node.runtimeSHA256).utf8)
    return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
  }
  private nonisolated static func arrivalActivateTree(_ source: URL, receipt: ArrivalReceipt, destinationFD: Int32,
    versionID: String) throws {
    guard let digest = receipt.portableTreeSHA256, try arrivalTreeDigest(source) == digest else { throw ArrivalFailure.integrity }
    let versions = try arrivalDirectoryAt(destinationFD, name: ".arrival", create: true)
    defer { close(versions) }
    var info = stat()
    if fstatat(versions, versionID, &info, AT_SYMLINK_NOFOLLOW) != 0 {
      guard errno == ENOENT else { throw ArrivalFailure.destination }
      let stageName = "stage-" + UUID().uuidString
      let stage = try arrivalDirectoryAt(versions, name: stageName, create: true)
      defer { close(stage) }
      try arrivalCopyTree(source, directory: stage)
      try arrivalWrite(JSONEncoder().encode(receipt), directory: stage, name: "receipt.json")
      guard try arrivalDigestAt(stage, name: "package").sha256 == receipt.packageSHA256,
        try arrivalDigestAt(stage, name: receipt.tool).sha256 == receipt.executableSHA256,
        try arrivalTreeDigestDescriptor(stage) == digest,
        fsync(stage) == 0, renameat(versions, stageName, versions, versionID) == 0,
        fsync(versions) == 0 else { throw ArrivalFailure.integrity }
    } else {
      let existing = try arrivalDirectoryAt(versions, name: versionID, create: false)
      defer { close(existing) }
      // Same artifact may never silently overwrite retained runtime/dependency
      // material. The keeper resolves a genuine replacement before this call.
      guard try arrivalDigestAt(existing, name: "package").sha256 == receipt.packageSHA256,
        try arrivalDigestAt(existing, name: receipt.tool).sha256 == receipt.executableSHA256,
        try arrivalTreeDigestDescriptor(existing) == digest else { throw ArrivalFailure.integrity }
    }
    let link = ".arrival-link-" + UUID().uuidString
    guard symlinkat(".arrival/" + versionID + "/" + receipt.tool, destinationFD, link) == 0,
      renameat(destinationFD, link, destinationFD, receipt.tool) == 0, fsync(destinationFD) == 0 else { throw ArrivalFailure.destination }
  }
}
