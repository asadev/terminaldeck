import Foundation
import TerminalDeckNativeCore

/// hooks.ts, ported. JSON hook groups are edited only by explicit owner actions and the boot repair pass. This
/// preserves unknown settings, foreign hook entries and matcher-group fields. Installing never writes Codex's
/// trusted_hash; that review remains inside the CLI.
public actor BackendSessionHookInstallation {
    public struct Status: Sendable {
        public let id: String
        public let file: String
        public let fileExists: Bool
        public let state: String
        public let installedEvents: [String]
        public let staleEvents: [String]
        public let missingEvents: [String]
        public let foreignHooks: Int
        public let foreignOwners: [String]
        public let backupPath: String?
        public let message: String
        func withMessage(_ text: String) -> Status {
            Status(id: id, file: file, fileExists: fileExists, state: state, installedEvents: installedEvents, staleEvents: staleEvents, missingEvents: missingEvents,
                   foreignHooks: foreignHooks, foreignOwners: foreignOwners, backupPath: backupPath, message: text)
        }
        public var wireValue: NativeRPCValue {
            .object([.init("id", .string(id)), .init("label", .string(BackendAccountProfile.providerLabel(id))), .init("file", .string(file)),
                .init("fileExists", .bool(fileExists)), .init("state", .string(state)), .init("installedEvents", .array(installedEvents.map(NativeRPCValue.string))),
                .init("staleEvents", .array(staleEvents.map(NativeRPCValue.string))), .init("missingEvents", .array(missingEvents.map(NativeRPCValue.string))),
                .init("foreignHooks", .number(Double(foreignHooks))), .init("foreignOwners", .array(foreignOwners.map(NativeRPCValue.string))),
                .init("backupPath", backupPath.map(NativeRPCValue.string) ?? .null), .init("message", .string(message))])
        }
    }
    public static let events: [String: [String]] = [
        "claude": ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest", "Notification", "Stop", "StopFailure", "SessionEnd"],
        // 3 Nov (#26): Codex 0.159.3 has a PermissionRequest hook (its hooks/list reads it from hooks.json, no warning).
        // It is the moment an approval is asked, so the session shows "Waiting for you" at once instead of after its
        // screen has been still 8 s. The command prints nothing (`-o /dev/null`), so Codex decides nothing from it and
        // asks the person as before. A new hook runs only once trusted in Codex ("Trust all", once).
        "codex": ["SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Stop"],
        "gemini": ["SessionStart", "BeforeAgent", "BeforeTool", "AfterTool", "AfterAgent", "Notification", "SessionEnd"],
    ]
    /// hooks.ts `HOOK_PROVIDERS.codex.requirement`, word for word.
    public static let codexRequirement = "Codex needs `hooks = true` in ~/.codex/config.toml [features], then Trust all once when it asks."
    /// hooks.ts `HOOK_PROVIDERS[id].requirement`: the step a press cannot take for the person (only Codex has one).
    static func requirement(_ provider: String) -> String? { provider == "codex" ? codexRequirement : nil }
    /// hook-server.ts `CONFIG_FILE`: the file name every copy's `-K` path ends in.
    static let endpointConfigFile = "hook-endpoint.conf"
    private let configuration: BackendAccountConfiguration
    private let endpoint: BackendSessionHookEndpoint
    private let files: [String: URL]
    private let offerFile: URL
    private let authorize: @Sendable (NativeRPCContext) throws -> Void
    private var arrivalProfiles: BackendAccountProfileStore?

    #if TD_HOST_ACCOUNT_BRIDGE
    private struct ArrivalHostCommit: Sendable {
        let authority: BackendHOSTAccountControlAuthority
        let context: BackendHOSTAccountControlContext
    }
    @TaskLocal private static var arrivalHostCommit: ArrivalHostCommit?
    #endif
    public init(configuration: BackendAccountConfiguration, endpoint: BackendSessionHookEndpoint,
                providerSettingsFiles: [String: URL], offerFile: URL,
                authorizeMutation: @escaping @Sendable (NativeRPCContext) throws -> Void,
                arrivalProfiles: BackendAccountProfileStore? = nil) throws {
        guard Set(providerSettingsFiles.keys) == Set(Self.events.keys), providerSettingsFiles.values.allSatisfy({ $0.isFileURL && $0.path.hasPrefix("/") }),
              offerFile.isFileURL, offerFile.path.hasPrefix("/") else { throw BackendSessionFailure.invalidInput("Hook settings paths must come from trusted account assembly.") }
        if let arrivalProfiles {
            try Self.requireProfileOwner(arrivalProfiles, configuration: configuration)
        }
        self.configuration = configuration; self.endpoint = endpoint; files = providerSettingsFiles; self.offerFile = offerFile; authorize = authorizeMutation
        self.arrivalProfiles = arrivalProfiles
    }

    // MARK: file access (hooks.ts `loadSettings`, `serialise`, `writeAtomic`, `backupOnce`)

    /// hooks.ts `LoadedSettings`.
    private struct Settings {
        let data: NativeRPCValue
        let exists: Bool
        /// Permission bits to write back, so a 0600 config stays 0600.
        let mode: mode_t
        let indent: String
        let trailingNewline: Bool
        let original: Data?
    }
    /// hooks.ts `SettingsError`: the rest of a sentence that starts with the file's path.
    private struct SettingsRefusal: Error { let detail: String }
    /// hooks.ts `HookWriteResult` minus `ok`: a refusal throws instead.
    private struct WriteResult { let message: String; let status: Status }
    private static let readLimit = 8 * 1024 * 1024
    /// hooks.ts `NEW_FILE_MODE`: a config we are about to hold a token in defaults to owner-only.
    private static let newFileMode: mode_t = 0o600

    private func settingsFile(_ provider: String) throws -> URL {
        guard Self.events[provider] != nil, let file = files[provider] else { throw BackendSessionFailure.unsupported("No trusted hook settings path was supplied for this provider.") }
        return file
    }
    /// hooks.ts `detectIndent`: the indent the file already uses, so writing back does not reformat it.
    static func detectIndent(_ text: String) -> String {
        guard let found = text.range(of: #"\n[ \t]+""#, options: .regularExpression) else { return "  " }
        return String(String.UnicodeScalarView(text[found].unicodeScalars.dropFirst().dropLast()))
    }
    private static func mode(of file: URL) -> mode_t {
        var info = stat()
        return stat(file.path, &info) == 0 ? info.st_mode & 0o777 : newFileMode
    }
    private func loadSettings(_ provider: String) throws -> Settings {
        try loadSettings(at: settingsFile(provider).resolvingSymlinksInPath())
    }
    private func loadSettings(at target: URL, maximum: Int = BackendSessionHookInstallation.readLimit) throws -> Settings {
        let bytes: Data?
        do { bytes = try BackendAccountFiles.boundedRead(target, maximum: maximum) } catch { throw SettingsRefusal(detail: "could not be read: \(error.localizedDescription)") }
        guard let bytes else { return Settings(data: .object([]), exists: false, mode: Self.newFileMode, indent: "  ", trailingNewline: true, original: nil) }
        let mode = Self.mode(of: target), text = String(decoding: bytes, as: UTF8.self)
        // An empty file is a fresh start, not a parse failure.
        if text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))).isEmpty {
            return Settings(data: .object([]), exists: true, mode: mode, indent: "  ", trailingNewline: true, original: bytes)
        }
        let parsed: NativeRPCValue
        // Comments, a trailing comma, a half-written edit: not understood well enough to rewrite without loss.
        do { parsed = try NativeRPCValue.parseJSON(bytes, maximumBytes: bytes.count) } catch { throw SettingsRefusal(detail: "is not valid JSON (\(error.localizedDescription)), so it was left untouched") }
        guard parsed.fields != nil else { throw SettingsRefusal(detail: "is not a JSON object, so it was left untouched") }
        return Settings(data: parsed, exists: true, mode: mode, indent: Self.detectIndent(text), trailingNewline: bytes.last == 0x0A, original: bytes)
    }
    /// hooks.ts `serialise`: `JSON.stringify(data, null, indent)` plus the trailing newline the file had.
    /// The two-space writer's leading runs are structural only (strings never hold a raw newline), so re-indenting
    /// line by line is exact.
    private static func serialise(_ settings: Settings, _ data: NativeRPCValue) throws -> Data {
        let pretty = String(decoding: try data.encodedJSON(pretty: true), as: UTF8.self), indent = String(settings.indent.unicodeScalars.prefix(10))
        let body = indent == "  " ? pretty : pretty.components(separatedBy: "\n").map { line in
            let spaces = line.unicodeScalars.prefix(while: { $0 == " " }).count
            return String(repeating: indent, count: spaces / 2) + String(String.UnicodeScalarView(line.unicodeScalars.dropFirst(spaces)))
        }.joined(separator: "\n")
        return Data((settings.trailingNewline ? body + "\n" : body).utf8)
    }
    /// hooks.ts `writeAtomic`: the resolved target, so a dotfiles symlink stays a symlink, then the mode it had.
    private func writeSettings(_ data: Data, mode: mode_t, to target: URL, expected: Data?) throws {
        // Same exclusion for ordinary install/sync and Arrival. Never keep it
        // across an await; a read-only precheck cannot substitute for this CAS.
        try BackendArrivalAISettings.withCurrentFileMutation(at: target, expected: expected) {
            try Self.withArrivalHostMutation {
                guard try BackendAccountFiles.boundedRead(target, maximum: max(data.count, expected?.count ?? 0)) == expected else {
                    throw CloudFailure.versionChanged
                }
                try BackendAccountFiles.writeAtomic(data, to: target)
                guard chmod(target.path, mode) == 0,
                      try BackendAccountFiles.boundedRead(target, maximum: data.count) == data,
                      Self.mode(of: target) == mode else { throw CloudFailure.checksumMismatch }
            }
        }
    }
    private static func withArrivalHostMutation<T>(_ operation: () throws -> T) throws -> T {
        #if TD_HOST_ACCOUNT_BRIDGE
        if let host = arrivalHostCommit {
            return try host.authority.arrivalWithCommit(context: host.context, operation: operation)
        }
        if BackendArrivalW4AI.mutationAuthority != nil || BackendArrivalW3Keys.mutationAuthority != nil {
            throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
        }
        #endif
        return try operation()
    }
    private func backup(_ provider: String) -> URL { configuration.dataDirectory.appendingPathComponent("hook/backups").appendingPathComponent(provider + "-settings.json") }
    private func existingBackup(_ provider: String) -> String? { FileManager.default.fileExists(atPath: backup(provider).path) ? backup(provider).path : nil }
    /// hooks.ts `backupOnce`: the pristine copy, taken before the first write and never again.
    private func backupOnce(_ provider: String, from target: URL) throws -> URL? {
        let copy = backup(provider)
        if FileManager.default.fileExists(atPath: copy.path) { return copy }
        // No source file yet: there is nothing to preserve.
        guard let bytes = try BackendAccountFiles.boundedRead(target, maximum: Self.readLimit) else { return nil }
        try BackendArrivalW4AI.withCurrentOwnerMutation {
            try BackendAccountFiles.writeAtomic(bytes, to: copy)
        }
        return copy
    }

    // MARK: hook structure (hooks.ts `isOurs` … `applyRemove`)

    private var marker: String { "# " + endpoint.appID + "-hook" }
    /// hooks.ts `isOurs`: the single test for ownership.
    private func ours(_ entry: NativeRPCValue) -> Bool { entry.fields != nil && entry["command"].string?.contains(marker) == true }
    /// hooks.ts `ownerOf` (`FOREIGN_MARKER_RE`): whose hook is this, if it announces itself the way ours does?
    static func owner(of entry: NativeRPCValue) -> String? {
        guard entry.fields != nil, let command = entry["command"].string,
              let pattern = try? NSRegularExpression(pattern: #"#\s*([a-z][a-z0-9_-]*)-hook\b"#, options: [.caseInsensitive]),
              let match = pattern.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
              let name = Range(match.range(at: 1), in: command) else { return nil }
        return command[name].lowercased()
    }
    /// hooks.ts `eventEntries`: only array values are events; Gemini keeps settings beside them.
    private static func eventEntries(_ hooks: NativeRPCValue) -> [(key: String, groups: [NativeRPCValue])] {
        (hooks.fields ?? []).compactMap { field in field.value.elements.map { (field.key, $0) } }
    }
    /// hooks.ts `hooksObject`.
    private static func hooksObject(_ data: NativeRPCValue) throws -> NativeRPCValue {
        let existing = data["hooks"]
        if existing == .missing { return .object([]) }
        guard existing.fields != nil else { throw SettingsRefusal(detail: "has a `hooks` key that is not an object, so it was left untouched") }
        return existing
    }
    /// hooks.ts `ourEntriesByEvent`, in file order.
    private func ourEntriesByEvent(_ hooks: NativeRPCValue) -> [(event: String, entries: [NativeRPCValue])] {
        Self.eventEntries(hooks).compactMap { event, groups in
            let entries = groups.flatMap { group -> [NativeRPCValue] in
                guard group.fields != nil, let list = group["hooks"].elements else { return [] }
                return list.filter { ours($0) }
            }
            return entries.isEmpty ? nil : (event, entries)
        }
    }
    /// hooks.ts `surveyForeign`: everything that is somebody else's, counted and attributed.
    private func surveyForeign(_ hooks: NativeRPCValue) -> (count: Int, owners: [String]) {
        var count = 0, owners = Set<String>()
        for (_, groups) in Self.eventEntries(hooks) {
            for group in groups {
                guard group.fields != nil, let entries = group["hooks"].elements else { continue }
                for entry in entries where entry.fields != nil && !ours(entry) {
                    count += 1
                    if let owner = Self.owner(of: entry) { owners.insert(owner) }
                }
            }
        }
        return (count, owners.sorted())
    }
    /// hooks.ts `buildEntry`.
    private func buildEntry(provider: String, event: String) -> NativeRPCValue {
        var entry = NativeRPCValue.object([.init("type", .string("command")), .init("command", .string(command(provider: provider, event: event)))])
        if provider == "claude" { entry = entry.setting("timeout", .number(5)) }
        if provider == "gemini" { entry = entry.setting("timeout", .number(5000)).setting("name", .string(endpoint.appID + "-hook")).setting("description", .string(configuration.appName + " session tracking")) }
        return entry
    }
    /// hooks.ts `stripOurs`: a group that arrived empty is kept; one we emptied is dropped.
    private func stripOurs(_ groups: [NativeRPCValue]) -> (groups: [NativeRPCValue], removed: Int) {
        var removed = 0, out: [NativeRPCValue] = []
        for group in groups {
            guard group.fields != nil, let entries = group["hooks"].elements else { out.append(group); continue }
            let kept = entries.filter { !ours($0) }, dropped = entries.count - kept.count
            removed += dropped
            if dropped == 0 { out.append(group); continue }
            if kept.isEmpty { continue }
            out.append(group.setting("hooks", .array(kept)))
        }
        return (out, removed)
    }
    /// hooks.ts `applyInstall`: our hooks replaced for one provider, everything else exactly as found.
    private func applyInstall(_ data: NativeRPCValue, provider: String) throws -> NativeRPCValue {
        let spec = Self.events[provider] ?? []
        var next = try Self.hooksObject(data)
        for (event, groups) in Self.eventEntries(next) {
            let kept = stripOurs(groups)
            guard kept.removed > 0 else { continue }
            next = kept.groups.isEmpty && !spec.contains(event) ? next.removing(event) : next.setting(event, .array(kept.groups))
        }
        for event in spec {
            let existing = next[event]
            if existing != .missing, existing.elements == nil { throw SettingsRefusal(detail: "has a `hooks.\(event)` that is not an array, so it was left untouched") }
            let group = NativeRPCValue.object([.init("matcher", .string("")), .init("hooks", .array([buildEntry(provider: provider, event: event)]))])
            next = next.setting(event, .array((existing.elements ?? []) + [group]))
        }
        return data.setting("hooks", next)
    }
    /// hooks.ts `applyRemove`: every trace of us, and nothing else.
    private func applyRemove(_ data: NativeRPCValue) throws -> (data: NativeRPCValue, removed: Int) {
        let hooks = try Self.hooksObject(data)
        var next = hooks, removed = 0
        for (event, groups) in Self.eventEntries(hooks) {
            let result = stripOurs(groups)
            guard result.removed > 0 else { continue }
            removed += result.removed
            next = result.groups.isEmpty ? next.removing(event) : next.setting(event, .array(result.groups))
        }
        if removed == 0 { return (data, 0) }
        return ((next.fields ?? []).isEmpty ? data.removing("hooks") : data.setting("hooks", next), removed)
    }

    // MARK: status (hooks.ts `readStatus`, `describe`)

    private static func detail(_ error: Error) -> String { (error as? SettingsRefusal)?.detail ?? error.localizedDescription }
    /// hooks.ts `describe`. Says nothing about other tools' hooks: the panel renders those from their own fields.
    private static func describe(_ events: [String], state: String, fileExists: Bool, staleCount: Int) -> String {
        switch state {
        case "complete": return "All \(events.count) events are installed and pointing at this run."
        case "stale": return "Installed, but \(staleCount) event\(staleCount == 1 ? "" : "s") point somewhere other than this copy of the app. Reinstall to aim them here."
        case "partial": return "Only some events are installed, so parts of a session go unreported."
        default: return fileExists ? "No hooks from this app in this file yet." : "This file does not exist yet; installing creates it."
        }
    }
    public func status(_ provider: String) -> Status {
        guard let spec = Self.events[provider], let file = files[provider] else {
            return Status(id: provider, file: "", fileExists: false, state: "error", installedEvents: [], staleEvents: [], missingEvents: [], foreignHooks: 0, foreignOwners: [],
                backupPath: nil, message: "No trusted hook settings path was supplied for this provider.")
        }
        let settings: Settings, hooks: NativeRPCValue
        do { settings = try loadSettings(provider); hooks = try Self.hooksObject(settings.data) } catch {
            // hooks.ts `errorStatus`.
            return Status(id: provider, file: file.path, fileExists: true, state: "error", installedEvents: [], staleEvents: [], missingEvents: spec, foreignHooks: 0,
                foreignOwners: [], backupPath: existingBackup(provider), message: file.path + " " + Self.detail(error))
        }
        let owned = ourEntriesByEvent(hooks), foreign = surveyForeign(hooks)
        var installed: [String] = [], stale: [String] = [], missing: [String] = []
        for event in spec {
            guard let entries = owned.first(where: { $0.event == event })?.entries, !entries.isEmpty else { missing.append(event); continue }
            // Byte-for-byte against the command this copy would write today.
            let expected = command(provider: provider, event: event)
            if entries.contains(where: { $0["command"].string == expected }) { installed.append(event) } else { stale.append(event) }
        }
        // Events an earlier version installed and this one no longer manages: ours for removal, not for health.
        let orphaned = owned.map(\.event).filter { !spec.contains($0) }
        let state = installed.count == spec.count ? "complete"
            : !stale.isEmpty && installed.count + stale.count == spec.count ? "stale"
            : installed.count + stale.count == 0 && orphaned.isEmpty ? "none" : "partial"
        return Status(id: provider, file: file.path, fileExists: settings.exists, state: state, installedEvents: installed, staleEvents: stale,
            missingEvents: missing, foreignHooks: foreign.count, foreignOwners: foreign.owners, backupPath: existingBackup(provider),
            message: Self.describe(spec, state: state, fileExists: settings.exists, staleCount: stale.count))
    }
    public func allStatus() -> [Status] { BackendAccountProfile.signInProviders.filter { files[$0] != nil }.map(status) }
    public func command(provider: String, event: String) -> String {
        Self.cloudCommand(endpoint: endpoint, provider: provider, event: event)
    }
    /// The same hook owner renders a received command for this instance, without installing anything.
    public nonisolated static func cloudCommand(endpoint: BackendSessionHookEndpoint, provider: String, event: String) -> String {
        let marker = "# " + endpoint.appID + "-hook"
        func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let keep = ["SessionStart", "UserPromptSubmit", "PostToolUse", "BeforeAgent", "AfterTool"].contains(event)
        return "/usr/bin/curl -s \(keep ? "" : "-o /dev/null ")--connect-timeout 1 --max-time 3 -X POST -H 'content-type: application/json' -H \"x-\(endpoint.appID)-session: $\(endpoint.sessionEnvironment)\" -K \(quoted(endpoint.configPath)) --data-binary @- \(quoted("http://localhost/hook/\(provider)/\(event)")) 2>/dev/null || true \(marker)"
    }

    /// Legacy assembly names the three exact default files. Active Arrival assembly
    /// uses the overload with the retained profiles owner, including inactive homes.
    public func arrivalDeclarations() -> @Sendable (BackendArrivalAISettings.Source, URL) throws -> [BackendArrivalAISettings.Binding] {
        let files = files, marker = marker
        return { source, file in
            guard source.format == .json else { return [] }
            guard files[source.provider]?.standardizedFileURL == file.standardizedFileURL else {
                if source.scope == .profile { throw BackendArrivalAISettings.Failure.incompleteInventory }
                return []
            }
            return try Self.endpointDeclarations(provider: source.provider, marker: marker, file: file)
        }
    }

    /// Bind the existing profile actor, never a profile list inferred from folders.
    /// This is inert; the enabled account assembly calls it before using G62.
    public func arrivalBindProfiles(_ profiles: BackendAccountProfileStore) throws {
        try Self.requireProfileOwner(profiles, configuration: configuration)
        if let current = arrivalProfiles, current !== profiles {
            throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
        }
        arrivalProfiles = profiles
    }

    private static func requireProfileOwner(_ profiles: BackendAccountProfileStore,
        configuration: BackendAccountConfiguration) throws {
        guard profiles.configuration.dataDirectory == configuration.dataDirectory,
              profiles.configuration.homeDirectory == configuration.homeDirectory else {
            throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
        }
    }

    public func arrivalDeclarations(profiles: BackendAccountProfileStore, paths: BackendArrivalPaths) async throws
        -> @Sendable (BackendArrivalAISettings.Source, URL) throws -> [BackendArrivalAISettings.Binding] {
        try arrivalBindProfiles(profiles)
        let homes = try await profiles.list()
        var targets: [String: URL] = [:]
        for profile in homes where Self.events[profile.provider] != nil {
            let key = profile.provider + "\0" + profile.id
            guard targets[key] == nil else { throw BackendArrivalAISettings.Failure.duplicateIdentity }
            targets[key] = try profileSettingsFile(profile).deletingLastPathComponent()
        }
        let declared = targets, marker = marker
        return { source, file in
            guard source.format == .json, Self.events[source.provider] != nil else { return [] }
            let names = source.provider == "claude" ? ["settings.json", "settings.local.json"]
                : source.provider == "codex" ? ["hooks.json"] : ["settings.json"]
            guard names.contains(file.lastPathComponent) else { return [] }
            guard try paths.project(source.file) == file.path else {
                throw BackendArrivalAISettings.Failure.incompleteInventory
            }
            if source.scope == .project {
                guard source.file.anchor == .project,
                      source.file.segments.suffix(2).first == "." + source.provider else {
                    throw BackendArrivalAISettings.Failure.incompleteInventory
                }
            } else {
                let key = source.provider + "\0" + source.profileId
                guard let expected = declared[key], expected.standardizedFileURL == file.deletingLastPathComponent().standardizedFileURL else {
                    throw BackendArrivalAISettings.Failure.incompleteInventory
                }
            }
            return try Self.endpointDeclarations(provider: source.provider, marker: marker, file: file)
        }
    }

    private func profileSettingsFile(_ profile: BackendAccountProfile) throws -> URL {
        guard Self.events[profile.provider] != nil, !profile.id.isEmpty,
              profile.configDir.hasPrefix("/"), !profile.configDir.contains("\0") else {
            throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
        }
        if profile.system {
            guard profile.id == BackendAccountProfile.systemID(profile.provider) else {
                throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
            }
            return try settingsFile(profile.provider)
        }
        let name = profile.provider == "codex" ? "hooks.json" : "settings.json"
        return URL(fileURLWithPath: profile.configDir, isDirectory: true).appendingPathComponent(name)
    }

    private static func endpointDeclarations(provider: String, marker: String, file: URL) throws
        -> [BackendArrivalAISettings.Binding] {
        guard let bytes = try BackendAccountFiles.boundedRead(file, maximum: Int.max) else {
            throw BackendArrivalAISettings.Failure.incompleteInventory
        }
        return try endpointBindings(in: NativeRPCValue.parseJSON(bytes, maximumBytes: bytes.count), provider: provider, marker: marker)
    }

    private static func endpointBindings(in value: NativeRPCValue, provider: String, marker: String) throws
        -> [BackendArrivalAISettings.Binding] {
        guard let spec = events[provider], value.fields != nil else {
            throw BackendArrivalAISettings.Failure.incompleteInventory
        }
        let hooks = try hooksObject(value)
        for event in spec where hooks[event] != .missing && hooks[event].elements == nil {
            throw BackendArrivalAISettings.Failure.incompleteInventory
        }
        var result: [BackendArrivalAISettings.Binding] = []
        for (event, groups) in eventEntries(hooks) {
            for (groupIndex, group) in groups.enumerated() {
                guard group.fields != nil, let entries = group["hooks"].elements else {
                    throw BackendArrivalAISettings.Failure.incompleteInventory
                }
                for (index, hook) in entries.enumerated() {
                    guard hook["command"].string?.contains(marker) == true else { continue }
                    // An unknown owned event must not leak a source endpoint into
                    // ordinary settings merely because this copy cannot generate it.
                    guard spec.contains(event) else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
                    let pointer = BackendArrivalAISettingsFields.pointer(["hooks", event, String(groupIndex), "hooks", String(index), "command"])
                    result.append(.init(pointer: pointer, projection: .instanceHook(provider + "/" + event)))
                }
            }
        }
        return result
    }

    /// Only owned command string tokens are spliced. Prose, foreign commands,
    /// Unicode escapes, order, indentation and newlines outside them stay exact.
    /// The ordinary JSON owner has already validated syntax; this locates tokens
    /// and independently reparses the resulting document before any final write.
    private static func replacingEndpointCommands(in original: Data, commands: [String: String],
        expected: NativeRPCValue) throws -> Data {
        let bytes = Array(original)
        var cursor = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        var edits: [(Range<Int>, Data)] = []
        func whitespace() {
            while cursor < bytes.count && [UInt8(0x20), 0x09, 0x0A, 0x0D].contains(bytes[cursor]) { cursor += 1 }
        }
        func take(_ byte: UInt8) throws {
            whitespace()
            guard cursor < bytes.count, bytes[cursor] == byte else { throw BackendArrivalAISettings.Failure.incompleteInventory }
            cursor += 1
        }
        func string() throws -> Range<Int> {
            whitespace()
            let start = cursor
            try take(0x22)
            while cursor < bytes.count {
                let byte = bytes[cursor]
                cursor += 1
                if byte == 0x22 { return start..<cursor }
                if byte == 0x5C { cursor += 1 }
            }
            throw BackendArrivalAISettings.Failure.incompleteInventory
        }
        func value(_ parts: [String]) throws {
            whitespace()
            guard cursor < bytes.count else { throw BackendArrivalAISettings.Failure.incompleteInventory }
            switch bytes[cursor] {
            case 0x7B:
                cursor += 1
                whitespace()
                if cursor < bytes.count, bytes[cursor] == 0x7D { cursor += 1; return }
                var keys = Set<String>()
                while true {
                    let range = try string(), token = Data(bytes[range])
                    guard let key = try NativeRPCValue.parseJSON(token, maximumBytes: token.count).string,
                          keys.insert(key).inserted else { throw BackendArrivalAISettings.Failure.incompleteInventory }
                    try take(0x3A)
                    try value(parts + [key])
                    whitespace()
                    guard cursor < bytes.count else { throw BackendArrivalAISettings.Failure.incompleteInventory }
                    if bytes[cursor] == 0x7D { cursor += 1; return }
                    try take(0x2C)
                }
            case 0x5B:
                cursor += 1
                whitespace()
                if cursor < bytes.count, bytes[cursor] == 0x5D { cursor += 1; return }
                var index = 0
                while true {
                    try value(parts + [String(index)])
                    index += 1
                    whitespace()
                    guard cursor < bytes.count else { throw BackendArrivalAISettings.Failure.incompleteInventory }
                    if bytes[cursor] == 0x5D { cursor += 1; return }
                    try take(0x2C)
                }
            case 0x22:
                let range = try string()
                if let command = commands[BackendArrivalAISettingsFields.pointer(parts)] {
                    edits.append((range, try NativeRPCValue.string(command).encodedJSON()))
                }
            default:
                while cursor < bytes.count && ![UInt8(0x20), 0x09, 0x0A, 0x0D, 0x2C, 0x5D, 0x7D].contains(bytes[cursor]) { cursor += 1 }
            }
        }
        try value([])
        whitespace()
        guard cursor == bytes.count, edits.count == commands.count else { throw BackendArrivalAISettings.Failure.incompleteInventory }
        var result = original
        for (range, replacement) in edits.reversed() { result.replaceSubrange(range, with: replacement) }
        guard try NativeRPCValue.parseJSON(result, maximumBytes: result.count) == expected else {
            throw BackendArrivalAISettings.Failure.verificationFailed
        }
        return result
    }

    public func arrivalInstanceHook(_ identity: String) throws -> String {
        let parts = identity.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, Self.events[parts[0]]?.contains(parts[1]) == true else {
            throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
        }
        return command(provider: parts[0], event: parts[1])
    }

    /// G62 returns only after the exact file owner has committed and read back.
    /// No detached task, boot sync, consent change, feature migration or other
    /// provider's file participates in an imported settings alignment.
    public func arrivalAlign(provider: String, profileId: String,
        authority: BackendArrivalW4AI.Authority) async throws {
        if let inherited = BackendArrivalW4AI.mutationAuthority,
           inherited.lifetime !== authority.lifetime || inherited.subject != authority.subject {
            throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
        }
        if let keys = BackendArrivalW3Keys.mutationAuthority, keys.account !== authority.lifetime {
            throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
        }
        try await authority.check()
        guard BackendArrivalAISettings.fileMutation != nil else {
            throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
        }
        #if TD_HOST_ACCOUNT_BRIDGE
        guard Self.arrivalHostCommit != nil else { throw BackendArrivalW4AI.Failure.ownerBindingUnavailable }
        #endif
        try refuseTestCopyWrite()
        let file: URL
        if let profiles = arrivalProfiles {
            guard let profile = try await profiles.find(profileId), profile.provider == provider else {
                throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
            }
            file = try profileSettingsFile(profile)
        } else {
            guard profileId == BackendAccountProfile.systemID(provider) else {
                throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
            }
            file = try settingsFile(provider)
        }
        try await authority.check()
        // Keep the lexical destination: only the real file owner can authorize
        // symlinks/current roots while reserving this exact target and original.
        let settings = try loadSettings(at: file, maximum: Int.max)
        if !settings.exists {
            // A readable, existing profile with no settings file has no installed
            // hooks. This is not an inventory acknowledgement or deletion intent.
            let parent = file.deletingLastPathComponent()
            let info = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isDirectory == true, info.isSymbolicLink != true,
                  FileManager.default.isReadableFile(atPath: parent.path) else {
                throw BackendArrivalAISettings.Failure.incompleteInventory
            }
            try await authority.check()
            return
        }
        let bindings = try Self.endpointBindings(in: settings.data, provider: provider, marker: marker)
        var next = settings.data
        var commands: [String: String] = [:]
        for binding in bindings {
            guard case .instanceHook(let identity) = binding.projection else {
                throw BackendArrivalW4AI.Failure.invalidEntry
            }
            let command = try arrivalInstanceHook(identity)
            commands[binding.pointer] = command
            next = try BackendArrivalAISettingsFields.setting(next, pointer: binding.pointer, value: .string(command))
        }
        if next != settings.data {
            guard let original = settings.original else { throw BackendArrivalAISettings.Failure.incompleteInventory }
            let bytes = try Self.replacingEndpointCommands(in: original, commands: commands, expected: next)
            try BackendArrivalW4AI.$mutationAuthority.withValue(authority) {
                try writeSettings(bytes, mode: settings.mode, to: file, expected: settings.original)
            }
        }
        try await authority.check()
    }

    #if TD_HOST_ACCOUNT_BRIDGE
    /// g85 supplies the actual retained authority/context, not a wire assertion
    /// or an approval Boolean. G56 is invoked inside the final file callback.
    public func arrivalAlign(provider: String, profileId: String,
        authority: BackendArrivalW4AI.Authority,
        hostAuthority: BackendHOSTAccountControlAuthority, context: BackendHOSTAccountControlContext) async throws {
        try await Self.$arrivalHostCommit.withValue(.init(authority: hostAuthority, context: context)) {
            try await self.arrivalAlign(provider: provider, profileId: profileId, authority: authority)
        }
    }
    #endif

    public func arrivalRequiredFiles(context: NativeRPCContext) async throws {
        try authorize(context)
        guard let authority = BackendArrivalW4AI.mutationAuthority else {
            throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
        }
        let needed = try BackendArrivalB5LaunchScope.current()
        try await authority.check()
        // The barrier concerns this resolved launch, not every installed or
        // inactive provider. Its explicit empty settings set is authoritative.
        for profile in needed.settingsProviders {
            try await arrivalAlign(provider: profile.provider, profileId: profile.profileId, authority: authority)
        }
    }

    // MARK: install / remove (hooks.ts `installHooks`, `removeHooks`)

    /// A test copy of the app (Info.plist `TDAgentConfigReadOnly`) never writes the
    /// person's own ~/.claude, ~/.codex or ~/.gemini: their running app owns those hooks.
    static var agentConfigReadOnly: Bool {
        Bundle.main.object(forInfoDictionaryKey: "TDAgentConfigReadOnly") as? Bool == true
            || ProcessInfo.processInfo.environment[NativeLaunchSwitches.agentConfigReadOnly] == "1"
    }
    private func refuseTestCopyWrite() throws {
        if Self.agentConfigReadOnly {
            throw BackendSessionFailure.unsupported("This is a test copy of the app: it leaves your agents' hook settings to your running Terminal Deck.")
        }
    }
    private func performInstall(_ provider: String) throws -> WriteResult {
        try refuseTestCopyWrite()
        let file = try settingsFile(provider), spec = Self.events[provider] ?? []
        let settings: Settings, next: NativeRPCValue
        do { settings = try loadSettings(provider); next = try applyInstall(settings.data, provider: provider) }
        catch { throw BackendSessionFailure.invalidInput(file.path + " " + Self.detail(error)) }
        let target = file.resolvingSymlinksInPath()
        let backup = try settings.exists ? backupOnce(provider, from: target) : nil
        try writeSettings(Self.serialise(settings, next), mode: settings.mode, to: target, expected: settings.original)
        let current = status(provider)
        // Codex's install repairs the deprecated feature flag in the same press. The hooks are written by now,
        // so a flag that cannot be repaired is said in the message, never reported as a failed install (#443).
        var migrated = ""
        if provider == "codex" {
            do { migrated = try migrateCodexFeatureFlag() }
            catch { migrated = "The deprecated codex_hooks flag in ~/.codex/config.toml could not be renamed: " + Self.detail(error) }
        }
        let note = backup.map { " The original was kept at \($0.path)." } ?? ""
        let flagNote = migrated.isEmpty ? "" : " " + migrated, requirement = Self.requirement(provider).map { " " + $0 } ?? ""
        return WriteResult(message: "Installed \(spec.count) hooks into \(file.path).\(note)\(flagNote)\(requirement)", status: current)
    }
    private func performRemove(_ provider: String) throws -> WriteResult {
        try refuseTestCopyWrite()
        let file = try settingsFile(provider)
        let settings: Settings
        do { settings = try loadSettings(provider) } catch { throw BackendSessionFailure.invalidInput(file.path + " " + Self.detail(error)) }
        guard settings.exists else { return WriteResult(message: "\(file.path) does not exist — nothing to remove.", status: status(provider)) }
        let result: (data: NativeRPCValue, removed: Int)
        do { result = try applyRemove(settings.data) } catch { throw BackendSessionFailure.invalidInput(file.path + " " + Self.detail(error)) }
        // Rewriting a file to produce a byte-identical result is pure risk.
        guard result.removed > 0 else { return WriteResult(message: "No hooks from this app were in \(file.path) — it was not modified.", status: status(provider)) }
        let target = file.resolvingSymlinksInPath()
        _ = try backupOnce(provider, from: target)
        try writeSettings(Self.serialise(settings, result.data), mode: settings.mode, to: target, expected: settings.original)
        // Turning any provider off withdraws the standing consent, and settles a never-asked offer. An unwritable
        // marker leaves the old answer standing; the removal itself succeeded and is what was asked about.
        try? recordOfferAnswer("declined")
        return WriteResult(message: "Removed \(result.removed) hook\(result.removed == 1 ? "" : "s") from \(file.path). Nothing else in the file was changed.", status: status(provider))
    }
    /// The returned status carries the write's sentence as its message (the RPC answers `{ok, message, status}` from it).
    public func install(_ provider: String, context: NativeRPCContext) throws -> Status {
        try authorize(context)
        let result = try performInstall(provider)
        return result.status.withMessage(result.message)
    }
    public func remove(_ provider: String, context: NativeRPCContext) throws -> Status {
        try authorize(context)
        let result = try performRemove(provider)
        return result.status.withMessage(result.message)
    }

    // MARK: boot repair (hooks.ts `syncInstalledHooks`, `staleHooksBelongToAnotherCopy`)

    /// hooks.ts `endpointConfigsNamedIn`: the single-quoted config paths our installed commands read their token from.
    private func endpointConfigsNamed(in hooks: NativeRPCValue) -> [String] {
        guard let quoted = try? NSRegularExpression(pattern: "'([^']*" + NSRegularExpression.escapedPattern(for: Self.endpointConfigFile) + ")'") else { return [] }
        var found: [String] = []
        for (_, entries) in ourEntriesByEvent(hooks) {
            for entry in entries {
                guard let written = entry["command"].string else { continue }
                // A command that came through the Cloud as a shell line may say this Mac's home folder as ${HOME}.
                let command = written.replacingOccurrences(of: "'\"${HOME}\"'", with: configuration.homeDirectory.path)
                for match in quoted.matches(in: command, range: NSRange(command.startIndex..., in: command)) {
                    if let range = Range(match.range(at: 1), in: command), !found.contains(String(command[range])) { found.append(String(command[range])) }
                }
            }
        }
        return found
    }
    /// hooks.ts `staleHooksBelongToAnotherCopy`: decided from the config path in the installed command, never from
    /// a probe — a closed copy still owns its hooks.
    func staleHooksBelongToAnotherCopy(_ provider: String) -> Bool {
        let ownConfig = endpoint.configPath
        if ownConfig.isEmpty { return false }
        let named: [String]
        do { named = endpointConfigsNamed(in: try Self.hooksObject(try loadSettings(provider).data)) } catch { return true }
        // No config path at all is a command from before the token moved out of line: ours to migrate.
        if named.isEmpty { return false }
        // A path in the home folder of someone who is not on this Mac came with a file from another Mac. No copy of the
        // app can own it here, so these are this app's hooks with a wrong address: ours to repair.
        let homes = BackendCloudAISettingsHomes(own: configuration.homeDirectory.path)
        return named.contains { $0 != ownConfig && homes.foreign(in: $0).isEmpty }
    }
    /// Run once at every app start (`NativeCompositionProduction.repairInstalledHooks`), and by the AI tool.
    public func sync(context: NativeRPCContext) throws -> [Status] {
        try authorize(context)
        // The flag belongs to no copy of this app, so it is repaired even when the hooks already read complete.
        _ = try? migrateCodexFeatureFlag()
        // Standing consent from the first-run offer covers an assistant installed later.
        let standing = offerAnswer() == "accepted"
        return BackendAccountProfile.signInProviders.filter { files[$0] != nil }.map { provider in
            let current = status(provider)
            let repair = (current.state == "stale" || current.state == "partial") && !staleHooksBelongToAnotherCopy(provider)
            let covered = standing && current.state == "none" && current.fileExists
            guard repair || covered else { return current }
            // Best-effort: a refresh that fails must not stop the app starting; the panel shows the real state.
            return (try? performInstall(provider))?.status ?? status(provider)
        }
    }

    /// hooks.ts `migratedCodexFeatures`: rename the deprecated `[features] codex_hooks` key to `hooks`, as a
    /// text transform so the rest of the person's TOML is carried through byte for byte.
    static func migratedCodexFeatures(_ toml: String) -> (changed: Bool, text: String) {
        let lines = toml.components(separatedBy: "\n")
        var inFeatures = false, hasHooks = false, deprecated: [Int] = []
        for (index, line) in lines.enumerated() {
            if let match = line.range(of: #"^\s*\[\[?([^\]]*)\]?\]\s*(?:#.*)?$"#, options: .regularExpression) {
                let inner = line[match].drop(while: { $0.isWhitespace }).drop(while: { $0 == "[" })
                let name = inner.prefix(while: { $0 != "]" })
                inFeatures = name.trimmingCharacters(in: .whitespaces) == "features"
                continue
            }
            guard inFeatures else { continue }
            if line.range(of: #"^\s*(?:"hooks"|hooks)\s*="#, options: .regularExpression) != nil { hasHooks = true }
            if line.range(of: #"^\s*(?:"codex_hooks"|codex_hooks)\s*="#, options: .regularExpression) != nil { deprecated.append(index) }
        }
        guard !deprecated.isEmpty else { return (false, toml) }
        if hasHooks { return (true, lines.enumerated().filter { !deprecated.contains($0.offset) }.map(\.element).joined(separator: "\n")) }
        var out: [String] = []
        for (index, line) in lines.enumerated() {
            if index == deprecated[0] {
                out.append(line.replacingOccurrences(of: #"(^\s*)(?:"codex_hooks"|codex_hooks)(\s*=)"#, with: "$1hooks$2", options: .regularExpression))
            } else if !deprecated.contains(index) { out.append(line) }
        }
        return (true, out.joined(separator: "\n"))
    }
    /// hooks.ts `migrateCodexFeatureFlag`: run the transform on `~/.codex/config.toml` with a once-only backup under
    /// the hook backups. A sentence when something changed, empty when there was nothing to do (including no file).
    private func migrateCodexFeatureFlag() throws -> String {
        if Self.agentConfigReadOnly { return "" }
        let file = configuration.homeDirectory.appendingPathComponent(".codex/config.toml"), target = file.resolvingSymlinksInPath()
        guard let bytes = try? BackendAccountFiles.boundedRead(target, maximum: 4 * 1024 * 1024) else { return "" }
        let mode = Self.mode(of: target)
        let migrated = Self.migratedCodexFeatures(String(decoding: bytes, as: UTF8.self))
        guard migrated.changed else { return "" }
        let backup = configuration.dataDirectory.appendingPathComponent("hook/backups").appendingPathComponent("codex-config.toml")
        if !FileManager.default.fileExists(atPath: backup.path) {
            // A backup that cannot be made is a reason not to rewrite the file.
            do {
                try BackendArrivalW4AI.withCurrentOwnerMutation { try BackendAccountFiles.writeAtomic(bytes, to: backup) }
            } catch { return "" }
        }
        try writeSettings(Data(migrated.text.utf8), mode: mode, to: target, expected: bytes)
        return "Renamed the deprecated codex_hooks flag to hooks in \(file.path), so Codex stops printing a deprecation line at every session start."
    }

    // MARK: first-run offer (hooks.ts `hookOfferAnswer` … `declineHookOffer`)

    /// hooks.ts `hookOfferAnswer`: absent, unreadable or unparseable all mean no answer on record.
    private func offerAnswer() -> String? {
        guard let bytes = try? BackendAccountFiles.boundedRead(offerFile, maximum: 4096), let parsed = try? NativeRPCValue.parseJSON(bytes) else { return nil }
        let answer = parsed["answer"].string
        return answer == "accepted" || answer == "declined" ? answer : nil
    }
    /// hooks.ts `recordHookOfferAnswer`.
    private func recordOfferAnswer(_ answer: String) throws {
        let clock = ISO8601DateFormatter(); clock.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let body = NativeRPCValue.object([.init("answer", .string(answer)), .init("at", .string(clock.string(from: Date())))])
        let bytes = try body.encodedJSON(pretty: true) + Data("\n".utf8)
        try BackendArrivalW4AI.withCurrentOwnerMutation { try BackendAccountFiles.writeAtomic(bytes, to: offerFile) }
    }
    /// hooks.ts `readHookOffer`: shown only with no answer on record, on a genuinely fresh machine (none of ours —
    /// or another copy's — anywhere), and with something to install into.
    public func offer() -> NativeRPCValue {
        let answered = offerAnswer(), statuses = allStatus()
        let eligible = statuses.filter { $0.fileExists && $0.state == "none" }
        let fresh = statuses.allSatisfy { $0.state != "complete" && $0.state != "stale" && $0.state != "partial" }
        let followUps = eligible.compactMap { Self.requirement($0.id) }
        return .object([.init("show", .bool(answered == nil && fresh && !eligible.isEmpty)), .init("answered", answered.map(NativeRPCValue.string) ?? .null),
            .init("eligible", .array(eligible.map(\.wireValue))), .init("followUps", .array(followUps.map(NativeRPCValue.string)))])
    }
    /// Accept is hooks.ts `acceptHookOffer` and answers its per-provider results (`{ok, message, status}`); decline is
    /// the `hooks:offer-decline` handler and answers the offer. Consent is recorded even when one install fails.
    public func answerOffer(accept: Bool, context: NativeRPCContext) throws -> NativeRPCValue {
        try authorize(context)
        guard accept else {
            // An unwritable marker means the strip returns next launch with a working button.
            try? recordOfferAnswer("declined")
            return offer()
        }
        // Not `offer().eligible`: a file that went unparseable since the strip was drawn gets install's refusal, in the results.
        let results = allStatus().filter { $0.fileExists && ($0.state == "none" || $0.state == "error") }.map { row -> NativeRPCValue in
            do {
                let result = try performInstall(row.id)
                return .object([.init("ok", .bool(true)), .init("message", .string(result.message)), .init("status", result.status.wireValue)])
            } catch {
                return .object([.init("ok", .bool(false)), .init("message", .string(error.localizedDescription)), .init("status", status(row.id).wireValue)])
            }
        }
        try? recordOfferAnswer("accepted")
        return .array(results)
    }
}
