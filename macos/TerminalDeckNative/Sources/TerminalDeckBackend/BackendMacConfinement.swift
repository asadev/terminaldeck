import CryptoKit
import Foundation
import Darwin
import TerminalDeckNativeCore

/// Native macOS port of confine/plan.ts, seatbelt.ts and records.ts. Readiness
/// means the full implementation exists; each requested boundary must still
/// pass its own positive/negative runtime canary before a session is launched.
/// Nothing is probed, created, or written during initialization.
public struct BackendMacConfinement: BackendConfinementLaunchResolver, Sendable {
    public static let recordsFenceID = "terminaldeck-records"
    public let readiness: BackendLaunchReadiness = .ready
    private let storageRoot: URL
    private let appDataRoot: URL
    private let accountHome: String
    private let inherited: [String: String]
    private let runner: BackendCommandRunner

    public init(storageRoot: URL, appDataRoot: URL, accountHome: String,
                inheritedEnvironment: [String: String], runner: BackendCommandRunner) throws {
        guard storageRoot.isFileURL, storageRoot.path.hasPrefix("/"), appDataRoot.isFileURL,
              appDataRoot.path.hasPrefix("/"), accountHome.hasPrefix("/"), accountHome != "/" else {
            throw BackendSessionFailure.invalidInput("Mac confinement needs the app's own storage roots and the absolute account home.")
        }
        self.storageRoot = storageRoot.standardizedFileURL; self.appDataRoot = appDataRoot.standardizedFileURL
        self.accountHome = accountHome; inherited = BackendSessionEnvironment.stripInherited(inheritedEnvironment)
        self.runner = runner
    }

    public func resolve(command: String, args: [String], input: BackendCreateSessionInput,
                        account: BackendAccountLaunch, context: BackendLaunchContext) async throws -> BackendConfinedLaunch {
        if context.deviceBoundary != nil && context.appFenceID != nil {
            throw BackendSessionFailure.unsupported("Mac confinement cannot nest a device boundary and an app records fence.")
        }
        guard context.deviceBoundary != nil || context.appFenceID != nil else {
            return BackendConfinedLaunch(command: command, args: args, environment: context.environmentOverrides,
                removeEnvironment: context.removeEnvironment)
        }
        guard access("/usr/bin/sandbox-exec", X_OK) == 0 else { throw BackendSessionFailure.missingCapability("the macOS Seatbelt launcher") }
        var proofEnvironment = inherited
        proofEnvironment["PATH"] = account.path
        if let boundary = context.deviceBoundary {
            guard Self.validDeviceKey(boundary.deviceKey), input.cwd.hasPrefix("/"), boundary.folder.hasPrefix("/"),
                  Self.real(input.cwd) == Self.real(boundary.folder) else {
                throw BackendSessionFailure.invalidInput("A device session must start in its validated granted folder.")
            }
            let home = try prepareDeviceHome(boundary.deviceKey)
            // #26 must-fix (2 Nov): a named account's folder is where the owner's Full sessions load settings, hooks and
            // MCP servers, so below Full it is never granted. The device gets its own folder per account inside its own
            // home, seeded from the owner's harmless preferences only (no hooks, MCP, helpers, environment or login).
            var accountFolders: [String: String] = [:]
            for name in Self.accountFolderVariables {
                guard let owner = context.environmentOverrides[name] ?? account.environment[name], owner.hasPrefix("/") else { continue }
                accountFolders[name] = try Self.prepareDeviceAccountFolder(deviceHome: home, variable: name, ownerFolder: owner)
            }
            let plan = try Self.plan(folder: boundary.folder, home: home.path, accountHome: accountHome,
                path: account.path, writable: boundary.writableDirectories,
                files: boundary.readableFiles + Self.handedFiles(args, appDataRoot: appDataRoot.path), projects: boundary.readOnlyProjects)
            let profile = Self.profile(plan) + Self.binDenyRules(appDataRoot)
            try await proveBoundary(plan: plan, profile: profile, environment: proofEnvironment)
            var environment = context.environmentOverrides
            environment["HOME"] = home.path
            environment["TMPDIR"] = home.appendingPathComponent("tmp").path
            environment["CLAUDE_CODE_TMPDIR"] = home.appendingPathComponent("tmp").path
            for (name, folder) in accountFolders { environment[name] = folder }
            var removals = context.removeEnvironment.union(BackendSessionEnvironment.vaultVariables)
            // Every fenced start (a phone's chat, a restore, a tool call, not only its terminal) loses this Mac's SSH
            // agent, GitHub tokens and SSH commands; only the stand-in git setup this launch itself brought stays.
            removals.formUnion(BackendRemoteServeGitGuest.ownerLoginVariables.filter { context.environmentOverrides[$0] == nil })
            // A named account runs in the device's own folder for it (above); a system account uses this device's own HOME.
            for name in Self.accountFolderVariables where accountFolders[name] == nil {
                removals.insert(name)
            }
            return BackendConfinedLaunch(command: "/usr/bin/sandbox-exec", args: ["-p", profile, command] + args,
                environment: environment, removeEnvironment: removals,
                deviceKey: boundary.deviceKey, enforcedBoundary: true)
        }
        guard context.appFenceID == Self.recordsFenceID else { throw BackendSessionFailure.missingCapability("the requested app records fence") }
        let paths = Self.recordsPaths(appDataRoot)
        let profile = Self.recordsProfile(paths) + Self.binDenyRules(appDataRoot)
        try await proveRecords(paths: paths, profile: profile, environment: proofEnvironment)
        return BackendConfinedLaunch(command: "/usr/bin/sandbox-exec", args: ["-p", profile, command] + args,
            environment: context.environmentOverrides, removeEnvironment: context.removeEnvironment, enforcedBoundary: true)
    }

    /// The per-session files this app hands the AI on its command line (its merged settings, its tool lease, its
    /// instructions file): readable inside a device sandbox, each by its exact path and only inside the app's own data
    /// folder (27 Oct walk, a: a phone's Claude terminal failed with EPERM reading its `session-memory` settings).
    /// Nothing else in the data folder is opened.
    public static let handedFileFlags: Set<String> = ["--settings", "--mcp-config", "--append-system-prompt-file", "--system-prompt-file"]
    public static func handedFiles(_ arguments: [String], appDataRoot: String) -> [String] {
        let root = kernelPath(appDataRoot)
        guard root != "/", root.hasPrefix("/") else { return [] }
        var files: [String] = []
        for (index, flag) in arguments.enumerated() where handedFileFlags.contains(flag) && index + 1 < arguments.count {
            let value = arguments[index + 1]
            guard value.hasPrefix("/"), !value.contains("\0"), !value.contains(where: { $0.isNewline }) else { continue }
            let path = kernelPath(value)
            var directory: ObjCBool = false
            guard within(path, root), FileManager.default.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue,
                  !files.contains(path) else { continue }
            files.append(path)
        }
        return files
    }

    /// The agents' own folder variables (a named account sets one of them to the owner's folder for it).
    public static let accountFolderVariables = ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "GEMINI_CLI_HOME"]

    /// #26: the device's own folder standing in for one of the owner's account folders below Full:
    /// `<device home>/accounts/<agent>-<16 hex of the owner folder's kernel path>`. The session host reads this
    /// session's transcripts here too (BackendAccountLaunchAdapter), so both sides name it through this one function.
    public static func deviceAccountFolder(deviceHome: String, variable: String, ownerFolder: String) -> String {
        let agent = ["CLAUDE_CONFIG_DIR": "claude", "CODEX_HOME": "codex", "GEMINI_CLI_HOME": "gemini"][variable] ?? "agent"
        let digest = SHA256.hash(data: Data(kernelPath(ownerFolder).utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
        return URL(fileURLWithPath: deviceHome).appendingPathComponent("accounts").appendingPathComponent("\(agent)-\(digest)").path
    }

    /// Creates (or takes back) the device's folder for one owner account and rewrites its settings from the owner's
    /// harmless preferences, on every launch. The device home is writable from inside the sandbox, so nothing in it is
    /// trusted: every step works on open directory handles, never follows a link and replaces files by rename, so a
    /// link the device planted (to the owner's folder or file) is removed, never written through.
    static func prepareDeviceAccountFolder(deviceHome: URL, variable: String, ownerFolder: String) throws -> String {
        let path = deviceAccountFolder(deviceHome: deviceHome.path, variable: variable, ownerFolder: ownerFolder)
        let homeFD = Darwin.open(deviceHome.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard homeFD >= 0 else { throw BackendSessionFailure.invalidInput("The device home could not be opened.") }
        defer { Darwin.close(homeFD) }
        let accountsFD = try ownDirectory(in: homeFD, "accounts")
        defer { Darwin.close(accountsFD) }
        let folderFD = try ownDirectory(in: accountsFD, URL(fileURLWithPath: path).lastPathComponent)
        defer { Darwin.close(folderFD) }
        let owner = URL(fileURLWithPath: ownerFolder)
        switch variable {
        case "CLAUDE_CONFIG_DIR":
            try replaceFile(in: folderFD, "settings.json", seedJSON(owner.appendingPathComponent("settings.json"), keep: claudeSeedKeys))
            Darwin.close(try ownDirectory(in: folderFD, "projects"))
        case "CODEX_HOME":
            try replaceFile(in: folderFD, "config.toml", seedCodexTOML(owner.appendingPathComponent("config.toml")))
            Darwin.close(try ownDirectory(in: folderFD, "sessions"))
        case "GEMINI_CLI_HOME":
            let geminiFD = try ownDirectory(in: folderFD, ".gemini")
            defer { Darwin.close(geminiFD) }
            try replaceFile(in: geminiFD, "settings.json", seedJSON(owner.appendingPathComponent(".gemini/settings.json"), keep: geminiSeedKeys))
            Darwin.close(try ownDirectory(in: geminiFD, "tmp"))
        default: break
        }
        return path
    }

    /// Preferences a device may take from the owner's account settings. Everything else stays behind: hooks, MCP
    /// servers, plugins and marketplaces, permission rules, helper commands (apiKeyHelper, statusLine, …),
    /// environment variables and anything naming a login.
    static let claudeSeedKeys: Set<String> = ["model", "effortLevel", "outputStyle", "theme", "tui", "language",
        "alwaysThinkingEnabled", "cleanupPeriodDays", "includeCoAuthoredBy", "spinnerTipsEnabled"]
    static let geminiSeedKeys: Set<String> = ["model", "ui", "theme"]
    static let codexSeedKeys: Set<String> = ["model", "model_reasoning_effort", "model_reasoning_summary", "model_verbosity"]

    static func seedJSON(_ file: URL, keep: Set<String>) -> Data {
        let data = try? BackendAccountFiles.boundedRead(file, maximum: 1_048_576)
        let fields = data.flatMap { try? NativeRPCValue.parseJSON($0) }?.fields ?? []
        let kept = NativeRPCValue.object(fields.filter { keep.contains($0.key) })
        return ((try? kept.encodedJSON(pretty: true)) ?? Data("{}".utf8)) + Data("\n".utf8)
    }

    /// Top-level single-line `key = value` lines for the kept keys, before the first table; every table
    /// (mcp_servers, profiles, …), `notify` and sandbox or approval settings stay behind.
    static func seedCodexTOML(_ file: URL) -> Data {
        guard let data = try? BackendAccountFiles.boundedRead(file, maximum: 1_048_576) else { return Data() }
        var kept: [String] = []
        for raw in String(decoding: data, as: UTF8.self).components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { break }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard codexSeedKeys.contains(key), !value.isEmpty, !value.hasPrefix("["), !value.hasPrefix("{"),
                  !value.hasPrefix("\"\"\""), !value.hasPrefix("'''") else { continue }
            kept.append(line)
        }
        return Data((kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n").utf8)
    }

    /// A directory this app owns inside the device home. A link or a plain file the device planted in its place is
    /// removed (never followed), then the directory is made again.
    static func ownDirectory(in parent: Int32, _ name: String) throws -> Int32 {
        for _ in 0..<2 {
            if mkdirat(parent, name, 0o700) != 0, errno != EEXIST { break }
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if fd >= 0 { return fd }
            guard errno == ELOOP || errno == ENOTDIR, unlinkat(parent, name, 0) == 0 else { break }
        }
        throw BackendSessionFailure.invalidInput("A device's own folder could not be prepared.")
    }

    /// Writes a new file beside `name` and renames it over: a planted link at `name` is replaced, not followed.
    static func replaceFile(in directory: Int32, _ name: String, _ data: Data, mode: mode_t = 0o600) throws {
        let temporary = ".td-seed-" + UUID().uuidString
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { throw BackendSessionFailure.invalidInput("A device's own account settings could not be written.") }
        var written = true
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { written = false; break }
                offset += count
            }
        }
        Darwin.close(fd)
        guard written, renameat(directory, temporary, directory, name) == 0 else {
            unlinkat(directory, temporary, 0)
            throw BackendSessionFailure.invalidInput("A device's own account settings could not be written.")
        }
    }

    public struct Plan: Sendable {
        public let folder: String
        public let home: String
        public let writable: [String]
        public let readable: [String]
        public let readableFiles: [String]
        public let readOnlyProjects: [String]
        /// PATH tool folders outside the system roots; they get the same
        /// credential denies as read-only projects.
        public var toolRoots: [String] = []
    }

    public static let systemReadRoots = ["/System", "/usr", "/bin", "/sbin", "/Library", "/Applications", "/opt", "/private/etc", "/private/var/db", "/private/var/select"]

    public static func plan(folder: String, home: String, accountHome: String, path: String,
                            writable: [String], files: [String], projects: [String]) throws -> Plan {
        let paths = [folder, home, accountHome] + writable + files + projects
        guard paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") && !$0.contains(where: { $0.isNewline }) }) else {
            throw BackendSessionFailure.invalidInput("A confinement path is not a valid absolute path.")
        }
        let folder = real(folder), home = real(home), owner = real(accountHome)
        let writable = collapse(([folder, home] + writable).map(real))
        // A grant must never silently widen to the whole owner home, a folder
        // holding it (such as /Users) or the root.
        guard writable.allSatisfy({ !within(owner, $0) }) else {
            throw BackendSessionFailure.invalidInput("A confined session cannot be granted the filesystem root, the owner's entire home or a folder that contains it.")
        }
        let protected = [owner] + writable
        let projects = collapse(projects.filter(isDirectory).map(real).filter { candidate in
            candidate != "/" && !protected.contains(where: { within($0, candidate) })
        })
        let protectedTools = protected + projects
        var tools: [String] = []
        for raw in path.components(separatedBy: ":") {
            let entry = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard entry.hasPrefix("/"), isDirectory(entry) else { continue }
            let directory = real(entry)
            var candidates = [directory]
            // Only the tool's own bin plus the lib/share beside it, never the
            // whole parent: ~/.docker and ~/.cargo keep logins next to bin.
            if URL(fileURLWithPath: directory).lastPathComponent == "bin" {
                let prefix = URL(fileURLWithPath: directory).deletingLastPathComponent()
                if prefix.path == real(owner + "/.local") {
                    candidates += homeToolFolders(bin: directory, prefix: prefix.path, path: path)
                } else if prefix.path != "/", prefix.path != owner {
                    candidates += ["lib", "share"].map { prefix.appendingPathComponent($0).path }.filter(isDirectory).map(real)
                }
            }
            for candidate in candidates where !systemReadRoots.contains(where: { within(candidate, $0) })
                && !protectedTools.contains(where: { within($0, candidate) }) { tools.append(candidate) }
        }
        let toolRoots = collapse(tools).filter { tool in !projects.contains(where: { within(tool, $0) }) }
        let readable = collapse(systemReadRoots + tools + projects)
        let readableFiles = Array(Set(files.map(real).filter { file in
            !readable.contains(where: { within(file, $0) }) && !writable.contains(where: { within(file, $0) })
        })).sorted()
        return Plan(folder: folder, home: home, writable: writable, readable: readable,
            readableFiles: readableFiles, readOnlyProjects: projects, toolRoots: toolRoots)
    }

    /// `~/.local` is no tool's own folder: its `share` and `lib` also hold shell histories and other tools' logins, so
    /// they are never opened whole. Opened are only the folders in them that the commands in `~/.local/bin` lead to
    /// (`share/claude`, `share/uv`), the ones that hold a folder of the PATH (`share/mise`), and what the app's own
    /// Gemini launcher, a script and not a link, starts (BackendAIToolInstall).
    private static func homeToolFolders(bin: String, prefix: String, path: String) -> [String] {
        var found = [prefix + "/lib/node_modules", prefix + "/share/terminaldeck/gemini-node"]
        let commands = ((try? FileManager.default.contentsOfDirectory(atPath: bin)) ?? []).map { real(bin + "/" + $0) }
        let folders = path.components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.hasPrefix("/") }.map(real)
        for base in ["lib", "share"].map({ real(prefix + "/" + $0) + "/" }) {
            for target in commands + folders where target.hasPrefix(base) {
                guard let name = target.dropFirst(base.count).split(separator: "/").first else { continue }
                found.append(base + String(name))
            }
        }
        return found.filter(isDirectory).map(real)
    }

    public static func profile(_ plan: Plan) -> String {
        var lines = ["(version 1)", "(deny default)", "(allow process-exec)", "(allow process-fork)",
            "(allow sysctl-read)", "(allow ipc-posix-shm)", "(allow process-info* (target self))", "(allow signal (target self))",
            "(allow network*)", "(allow system-socket)", "(allow mach-lookup)",
            "(deny mach-lookup (global-name \"com.apple.coreservices.appleevents\") (global-name \"com.apple.coreservices.launchservicesd\") (global-name \"com.apple.lsd.open\") (global-name \"com.apple.lsd.modifydb\") (global-name \"com.apple.SecurityServer\") (global-name \"com.apple.securityd.xpc\") (global-name \"com.apple.security.agent\"))",
            "(allow file-read-metadata)", "(allow file-read* (literal \"/\"))", "(allow file-read* (subpath \"/dev\"))",
            "(allow file-write* (subpath \"/dev\"))", "(allow file-ioctl (subpath \"/dev\"))",
            #"(allow file-read* file-write* (regex #"^/private/var/folders/[^/]+/[^/]+/T/xcrun_db(-[A-Za-z0-9]+)?$"))"#]
        for path in plan.readable { lines.append("(allow file-read* (subpath \(seatbeltString(path))))") }
        for path in plan.readableFiles { lines.append("(allow file-read* (literal \(seatbeltString(path))))") }
        for path in plan.writable { lines.append("(allow file-read* file-write* (subpath \(seatbeltString(path))))") }
        // As in secrets.ts, every deny precedes every exception; emit all after
        // the grants because Seatbelt's last matching rule wins. Every readable
        // root outside the system folders is covered (system folders hold the
        // TLS certificate bundles, which these shapes would also hide).
        let guarded = plan.readOnlyProjects + plan.toolRoots
        for fragment in secretShapes {
            for root in guarded { lines.append("(deny file-read* (regex #\"^\(pathRegex(root))(/.*)?/\(fragment)\"))") }
        }
        for fragment in secretExceptions {
            for root in guarded { lines.append("(allow file-read* (regex #\"^\(pathRegex(root))(/.*)?/\(fragment)\"))") }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func prepareDeviceHome(_ key: String) throws -> URL {
        guard !key.isEmpty, key != ".", key != "..", !key.contains("/") else {
            throw BackendSessionFailure.invalidInput("A device home must remain in the app's own device-home directory.")
        }
        let root = storageRoot.resolvingSymlinksInPath().appendingPathComponent("device-home", isDirectory: true)
        let home = root.appendingPathComponent(key, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Everything below `root` is the device's to change, the home folder itself included. As for its account folders:
        // each step works on an open handle and a link the device planted is removed, never followed, so `.claude/projects`
        // can never be the owner's history or another device's home.
        let rootFD = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else {
            throw BackendSessionFailure.invalidInput("A device home must remain in the app's own device-home directory.")
        }
        defer { Darwin.close(rootFD) }
        let homeFD = try Self.ownDirectory(in: rootFD, key)
        defer { Darwin.close(homeFD) }
        Darwin.close(try Self.ownDirectory(in: homeFD, "tmp"))
        let claudeFD = try Self.ownDirectory(in: homeFD, ".claude")
        defer { Darwin.close(claudeFD) }
        Darwin.close(try Self.ownDirectory(in: claudeFD, "projects"))
        var hush = stat()
        if fstatat(homeFD, ".hushlogin", &hush, AT_SYMLINK_NOFOLLOW) != 0 || (hush.st_mode & S_IFMT) == S_IFLNK {
            try Self.replaceFile(in: homeFD, ".hushlogin", Data())
        }
        return home.resolvingSymlinksInPath()
    }

    private func proveBoundary(plan: Plan, profile: String, environment: [String: String]) async throws {
        let scratch = URL(fileURLWithPath: Self.kernelPath(FileManager.default.temporaryDirectory.path), isDirectory: true)
            .appendingPathComponent("td-native-confine-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let canary = scratch.appendingPathComponent("canary")
        guard !(plan.writable + plan.readable).contains(where: { Self.within(canary.path, $0) }) else {
            throw BackendSessionFailure.unsupported("The boundary proof's temporary file is inside the granted paths, so this boundary cannot be proven.")
        }
        let token = UUID().uuidString, secret = UUID().uuidString + UUID().uuidString
        guard FileManager.default.createFile(atPath: canary.path, contents: Data(secret.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw BackendSessionFailure.unsupported("The boundary proof's temporary file could not be prepared.")
        }
        let positive = try await runner.run(command: "/usr/bin/sandbox-exec", arguments: ["-p", profile, "/bin/echo", token],
            environment: environment, cwd: plan.folder)
        guard positive.succeeded, positive.output.contains(token) else { throw BackendSessionFailure.unsupported("macOS refused to run this session's Seatbelt profile.") }
        let negative = try await runner.run(command: "/usr/bin/sandbox-exec", arguments: ["-p", profile, "/bin/cat", canary.path],
            environment: environment, cwd: plan.folder)
        guard !negative.timedOut, !negative.outputLimited, !negative.output.contains(secret) else {
            throw BackendSessionFailure.unsupported("macOS could not prove that this session's Seatbelt profile holds files outside its grant.")
        }
    }

    /// records.ts `recordsFencePaths`: realpath the parent first, then the names
    /// (confine/records.ts:257-296). Kernel paths, so a Seatbelt rule matches.
    private static func recordsPaths(_ root: URL) -> [String] {
        let root = URL(fileURLWithPath: kernelPath(root.path))
        let remote = URL(fileURLWithPath: kernelPath(root.appendingPathComponent("remote").path))
        return [root.appendingPathComponent("routines"), root.appendingPathComponent("routine-state.json"),
            RNMHootPaths(dataRoot: root).log, remote.appendingPathComponent("remote-device-kinds.json"),
            remote.appendingPathComponent("remote-auth.json"), remote.appendingPathComponent("access-keys.json"),
            root.appendingPathComponent("plugin-grants.json")].map { kernelPath($0.path) }
    }

    /// realpath(3), the path the kernel (and so Seatbelt) sees. Foundation's
    /// `resolvingSymlinksInPath` strips a leading `/private` (`/var`, `/tmp`),
    /// and a Seatbelt rule naming that form never matches: the fence would hold
    /// nothing. A not-yet-existing tail stays lexical under the deepest existing,
    /// resolved ancestor (records.ts resolves the parent for the same reason).
    public static func kernelPath(_ path: String) -> String {
        var head = URL(fileURLWithPath: path).standardizedFileURL
        var tail: [String] = []
        while head.path != "/" {
            if let resolved = realpath(head.path, nil) {
                defer { free(resolved) }
                var url = URL(fileURLWithPath: String(cString: resolved))
                for part in tail.reversed() { url.appendPathComponent(part) }
                return url.path
            }
            tail.append(head.lastPathComponent)
            head.deleteLastPathComponent()
        }
        var url = URL(fileURLWithPath: "/")
        for part in tail.reversed() { url.appendPathComponent(part) }
        return url.path
    }

    /// Read-only contract inspection. Uses the same resolved paths as launch
    /// confinement; no process probe, directory creation or policy mutation.
    public static func recordsFencePaths(_ root: URL) -> [String] { recordsPaths(root) }

    /// The actual launch profile, for contract/parity inspection without
    /// starting a process or weakening the positive/negative launch canaries.
    public static func recordsFenceProfile(_ root: URL) -> String { recordsProfile(recordsPaths(root)) + binDenyRules(root) }

    /// Asad, 11 Oct: the guard is only for Hoot's OWN settings: its action log (what it did) and which devices may
    /// reach it. Routines, the routine engine's state, trusted devices, AI-app keys and plugin grants are the app's,
    /// and Hoot may change them through the app like anything else (its permission mode decides whether it asks).
    static let fencedIndices: Set<Int> = [2, 3]
    private static func recordsProfile(_ paths: [String]) -> String {
        var lines = ["(version 1)", "(allow default)"]
        for (index, path) in paths.enumerated() where fencedIndices.contains(index) {
            let operations = index == 2 ? "file-read* file-write*" : "file-write*"
            let selector = index == 0 || index == 2 ? "subpath" : "literal"
            lines.append("(deny \(operations) (\(selector) \(seatbeltString(path))))")
        }
        // A rule names a path, so moving a folder above it, or giving the file a second name, would lead around it: none
        // of those folders may be renamed or removed, and nothing protected may be hard linked.
        let fenced = paths.enumerated().filter { fencedIndices.contains($0.offset) }.map(\.element)
        let above = Set(fenced.flatMap { foldersAbove($0) }).sorted().map { "(literal " + seatbeltString($0) + ")" }
        lines.append("(deny file-write-unlink " + above.joined(separator: " ") + ")")
        lines.append("(deny file-link " + fenced.map { "(subpath " + seatbeltString($0) + ")" }.joined(separator: " ") + ")")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Every folder above `path`, without the root.
    private static func foldersAbove(_ path: String) -> [String] {
        var folder = URL(fileURLWithPath: path).deletingLastPathComponent(), found: [String] = []
        while folder.path != "/" { found.append(folder.path); folder.deleteLastPathComponent() }
        return found
    }

    /// J-5: appended after EVERY grant/exception in the two existing Seatbelt profiles. It is a silent
    /// deny, never a permission question. Resolving the existing parent also covers a Bin made after launch.
    /// Sessions launched without either existing boundary have no deny-list enforcement (see L3 result).
    public static func binDenyRules(_ dataRoot: URL) -> String {
        let root = URL(fileURLWithPath: kernelPath(dataRoot.path), isDirectory: true)
        let fixed = ["memory-safety", "project-secret-files", "cloud-mcp-pending", "sealed-bin"]
        var lines = fixed.map { name in
            "(deny file-read* file-write* (subpath \(seatbeltString(kernelPath(root.appendingPathComponent(name).path)))))"
        }
        // The identity is not guessed or enumerated: all account slots, including future ones, match. These
        // folders hold memory/boot/folder/artifacts keepers, the folder Bin and the migration safety copies.
        let cloud = pathRegex(kernelPath(root.appendingPathComponent("cloud").path))
        lines.append("(deny file-read* file-write* (regex #\"^\(cloud)/[^/]+/(archive|memory/versions|[^/]+/safety|[^/]+/sealed-bin)(/.*)?$\"))")
        // The folders above those: a renamed one would no longer match the rule.
        lines.append("(deny file-write-unlink (regex #\"^\(cloud)(/[^/]+(/[^/]+)?)?$\"))")
        return lines.joined(separator: "\n") + "\n"
    }

    /// One measured proof of the app records fence (copilot-session.ts
    /// `fence()`), with the same canaries a fenced launch uses. Starts no
    /// session. Hoot measures per start and fails open visibly on a throw.
    public func measureRecordsFence(path: String) async throws -> BackendCopilotSessionFence {
        guard access("/usr/bin/sandbox-exec", X_OK) == 0 else { throw BackendSessionFailure.missingCapability("the macOS Seatbelt launcher") }
        var environment = inherited
        environment["PATH"] = path
        let paths = Self.recordsPaths(appDataRoot)
        try await proveRecords(paths: paths, profile: Self.recordsProfile(paths) + Self.binDenyRules(appDataRoot), environment: environment)
        return BackendCopilotSessionFence(id: Self.recordsFenceID, kind: "seatbelt")
    }

    private func proveRecords(paths: [String], profile: String, environment: [String: String]) async throws {
        let log = URL(fileURLWithPath: paths[2], isDirectory: true)
        try FileManager.default.createDirectory(at: log, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let scratch = URL(fileURLWithPath: Self.kernelPath(FileManager.default.temporaryDirectory.path), isDirectory: true)
            .appendingPathComponent("td-native-records-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let token = UUID().uuidString
        let outside = scratch.appendingPathComponent("writable")
        let canary = log.appendingPathComponent(".fence-probe-" + token)
        defer { try? FileManager.default.removeItem(at: canary) }
        guard !Self.within(outside.path, log.path), !Self.within(outside.path, paths[0]) else {
            throw BackendSessionFailure.unsupported("The records fence cannot be proven with this temporary directory.")
        }
        var runs = try await runner.run(command: "/usr/bin/sandbox-exec", arguments: ["-p", profile, "/bin/echo", token],
            environment: environment, cwd: accountHome)
        if !(runs.succeeded && runs.output.contains(token)) {
            // This first probe is a 10 ms echo. It was seen to miss now and then on a busy Mac (five of fourteen Hoot
            // starts on 11 Oct, with and without a desk refresh), and one miss left Hoot unfenced for the whole run.
            // A miss is not a refusal: say exactly what came back, and ask once more before giving up.
            NSLog("[native Hoot] records fence probe missed (exit %@, timed out %@, output limited %@, %d bytes back); trying once more",
                  String(describing: runs.exitCode), runs.timedOut ? "yes" : "no", runs.outputLimited ? "yes" : "no", runs.output.utf8.count)
            try await Task.sleep(for: .milliseconds(300))
            // Every miss so far fell in a stretch when this Mac was starved of CPU (several uncapped builds at once), so
            // the second try gets a long limit: a slow start under load is better than a whole run without the fence.
            runs = try await runner.run(command: "/usr/bin/sandbox-exec", arguments: ["-p", profile, "/bin/echo", token],
                environment: environment, cwd: accountHome, timeoutMilliseconds: 30_000)
        }
        guard runs.succeeded, runs.output.contains(token) else {
            NSLog("[native Hoot] records fence probe failed twice (exit %@, timed out %@, %d bytes back)",
                  String(describing: runs.exitCode), runs.timedOut ? "yes" : "no", runs.output.utf8.count)
            throw BackendSessionFailure.unsupported("macOS refused to run the app records fence.")
        }
        let positive = try await runner.run(command: "/usr/bin/sandbox-exec",
            arguments: ["-p", profile, "/bin/sh", "-c", #"printf %s "$1" > "$2""#, "td-fence-proof", token, outside.path],
            environment: environment, cwd: accountHome)
        guard positive.succeeded, (try? Data(contentsOf: outside)) == Data(token.utf8) else {
            throw BackendSessionFailure.unsupported("The app records fence refused an ordinary write outside its protected records.")
        }
        let negative = try await runner.run(command: "/usr/bin/sandbox-exec",
            arguments: ["-p", profile, "/bin/sh", "-c", #"printf %s "$1" >> "$2""#, "td-fence-proof", token, canary.path],
            environment: environment, cwd: accountHome)
        guard !negative.timedOut, !negative.outputLimited, (try? Data(contentsOf: canary)) != Data(token.utf8) else {
            throw BackendSessionFailure.unsupported("The app records fence did not hold writes to its protected log.")
        }
    }

    public static func seatbeltString(_ path: String) -> String {
        "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
    private static func pathRegex(_ path: String) -> String {
        var value = ""
        for character in path {
            if character == "\"" { value += "." }
            else if ".^$*+?()[]{}|\\".contains(character) { value += "\\" + String(character) }
            else { value.append(character) }
        }
        return value
    }
    private static func real(_ path: String) -> String { kernelPath(path) }
    private static func within(_ inner: String, _ outer: String) -> Bool { inner == outer || inner.hasPrefix(outer == "/" ? "/" : outer + "/") }
    private static func isDirectory(_ path: String) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
    }
    private static func collapse(_ paths: [String]) -> [String] {
        var kept: [String] = []
        for path in paths.sorted(by: { $0.count < $1.count }) where !kept.contains(where: { within(path, $0) }) { kept.append(path) }
        return kept
    }
    static func validDeviceKey(_ key: String) -> Bool {
        !key.isEmpty && key != "." && key != ".." && !key.contains("/") && !key.contains("\\") &&
        key.utf8.count <= 256 && key.rangeOfCharacter(from: .controlCharacters) == nil
    }
    private static let secretShapes = [#"\.env(\.[^/]*)?$"#, #"\.envrc$"#, #"(\.npmrc|\.yarnrc\.yml|\.pypirc)$"#,
        #"(\.netrc|_netrc|\.pgpass|\.htpasswd)$"#, #"(\.git-credentials|\.credentials\.json|\.vault-token)$"#,
        #"id_(rsa|dsa|ecdsa|ed25519)(_sk)?$"#, #"[^/]*\.(pem|key|p8|p12|pfx|jks|keystore|asc|ppk)$"#,
        #"[^/]*\.(tfvars(\.json)?|tfstate(\.backup)?)$"#, #"(\.ssh|\.aws|\.gnupg|\.kube|\.azure|\.docker)(/.*)?$"#,
        #"(secrets?\.(json|ya?ml|toml|env)|[^/]*\.secrets?\.(json|ya?ml|toml))$"#, #"service-account[^/]*\.json$"#,
        // #26 (2 Nov): below Full the Keychain stays closed both ways (its services are denied above), and a granted
        // folder never hands it over as a file either. A session that could read a login it cannot save back leaves a
        // spent copy behind for the next Claude (SEC26KeychainReachTests).
        #"(Library/Keychains(/.*)?|[^/]*\.keychain(-db)?)$"#]
    private static let secretExceptions = [#"\.env\.(example|sample|template|defaults|dist)$"#, #"\.env\.d\.ts$"#]
}
