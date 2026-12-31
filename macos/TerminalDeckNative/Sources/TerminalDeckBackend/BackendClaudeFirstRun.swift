import Foundation
import Darwin
import CryptoKit
import TerminalDeckNativeCore

/// Prepare Claude's setup gates by editing only the named JSON values. Preserve every unrelated byte,
/// number spelling, file permission and saved permission mode. Never write credential approvals or suffixes.
public enum BackendClaudeFirstRun {
    public static let key = "hasCompletedOnboarding"
    static let themes: Set<String> = ["auto", "dark", "light", "dark-daltonized", "light-daltonized", "dark-ansi", "light-ansi"]

    public static func configFile(configDirectory: String?, home: String) -> URL {
        if let configDirectory, !configDirectory.isEmpty { return URL(fileURLWithPath: configDirectory).appendingPathComponent(".claude.json") }
        return URL(fileURLWithPath: home).appendingPathComponent(".claude.json")
    }

    /// The runner's loaded test bundle is the mark; the real app's preparation is unchanged.
    /// Check before any config read or directory creation, including an empty-environment fallback.
    static func permitsTestPreparation(configDirectory: String?, home: String, testProcess: Bool, realHome: String) -> Bool {
        guard testProcess else { return true }
        let folder = configFile(configDirectory: configDirectory, home: home).deletingLastPathComponent()
            .standardizedFileURL.resolvingSymlinksInPath().path
        let real = URL(fileURLWithPath: realHome).standardizedFileURL.resolvingSymlinksInPath().path
        return folder != real && folder != real + "/.claude" && !folder.hasPrefix(real + "/.claude/")
    }

    /// Claude indexes the exact normalized cwd, not its git root or an ancestor. Choosing an alias approves
    /// its target only; the home directory itself is approved only when it is the selected folder.
    static func projectKey(_ folder: String) throws -> String {
        guard folder.hasPrefix("/"), !folder.contains("\0") else { throw EditFailure.invalid }
        return URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping
    }

    /// Interactive API accounts use Claude's explicit helper rather than its saved-key confirmation.
    /// This reads metadata only; the credential is read at exec by BackendAPIAccountEnvironment.
    /// Keep ONE --settings, including existing memory/agent hooks. A settings file is never inlined into
    /// argv or edited in place: its derived private copy is passed only to this launch, not settings.json.
    static func terminalArguments(_ arguments: [String], environment: [String: String], automatic: Bool = false,
                                  execSupportsHelper: Bool = true) throws -> (arguments: [String], usesHelper: Bool) {
        guard execSupportsHelper else { return (arguments, false) }
        guard let reference = environment[BackendAPIAccountRecord.referenceVariable] else { return (arguments, false) }
        let record = try BackendAPIAccountRecord.fromReference(reference)
        guard record.kind == .anthropic else { return (arguments, false) }
        var settings: [String: Any] = [:], rest: [String] = [], index = 0, usedFile = false
        var source: [UInt8]?, settingsCount = 0
        do {
            while index < arguments.count {
                let value: String
                if arguments[index] == "--settings" {
                    guard index + 1 < arguments.count else { throw EditFailure.invalid }
                    value = arguments[index + 1]; index += 2
                } else if arguments[index].hasPrefix("--settings=") {
                    value = String(arguments[index].dropFirst("--settings=".count)); index += 1
                } else { rest.append(arguments[index]); index += 1; continue }
                let bytes: Data
                if value.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") { bytes = Data(value.utf8) }
                else {
                    guard value.hasPrefix("/"), let data = try BackendAccountFiles.boundedRead(URL(fileURLWithPath: value), maximum: 2 * 1024 * 1024) else { throw EditFailure.invalid }
                    bytes = data; usedFile = true
                }
                guard bytes.count <= 2 * 1024 * 1024,
                      let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { throw EditFailure.invalid }
                settingsCount += 1; source = settingsCount == 1 ? Array(bytes) : nil
                let oldEnvironment = settings["env"] as? [String: Any] ?? [:]
                settings = DeckMemorySessionHook.merged(settings, object)
                if let added = object["env"] as? [String: Any] { settings["env"] = oldEnvironment.merging(added) { _, later in later } }
            }
            settings["apiKeyHelper"] = "/usr/bin/printenv " + BackendAPIAccountEnvironment.claudeHelperVariable
            if automatic { settings["skipAutoPermissionPrompt"] = true }
            var variables = settings["env"] as? [String: Any] ?? [:]
            // The helper is this launch's explicit auth choice; a saved environment must not outrank it.
            variables["ANTHROPIC_API_KEY"] = ""; variables["ANTHROPIC_AUTH_TOKEN"] = ""
            // An empty value is absent to both Claude scrub predicates. "0" would also switch OFF its
            // credential-only local-agent scrub, so it must not be used here.
            variables[BackendAPIAccountEnvironment.subprocessScrub] = ""
            variables["CLAUDE_CODE_ENTRYPOINT"] = "local-agent"; variables["CLAUDE_CODE_MCP_ALLOWLIST_ENV"] = "0"
            // This reserved variable belongs only to exec's private environment. A settings env block
            // would override it before the helper runs; refuse instead of copying or guessing its value.
            guard variables[BackendAPIAccountEnvironment.claudeHelperVariable] == nil else { throw EditFailure.invalid }
            settings["env"] = variables
            let bytes: Data
            if let source {
                // The ordinary memory/agent launch has one private settings file. Preserve every other
                // byte in its derived copy too, including large numbers, rather than round-tripping it.
                var edited = try JSONEdit.set(source, path: ["apiKeyHelper"], value: try JSONEdit.quoted("/usr/bin/printenv " + BackendAPIAccountEnvironment.claudeHelperVariable))
                if automatic { edited = try JSONEdit.set(edited, path: ["skipAutoPermissionPrompt"], value: Array("true".utf8)) }
                for name in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", BackendAPIAccountEnvironment.subprocessScrub, "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_MCP_ALLOWLIST_ENV"] {
                    guard let value = variables[name] as? String else { throw EditFailure.invalid }
                    edited = try JSONEdit.set(edited, path: ["env", name], value: try JSONEdit.quoted(value))
                }
                bytes = Data(edited)
            } else { bytes = try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys, .withoutEscapingSlashes]) }
            guard bytes.count <= 2 * 1024 * 1024 else { throw EditFailure.invalid }
            if usedFile {
                let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                let file = try plainPath(record.home.appendingPathComponent("terminal-launch-settings").appendingPathComponent(hash + ".json"), home: NSHomeDirectory())
                if try BackendAccountFiles.boundedRead(file, maximum: 2 * 1024 * 1024) != bytes { try BackendAccountFiles.writeAtomic(bytes, to: file) }
                return (rest + ["--settings", file.path], true)
            }
            return (rest + ["--settings", String(decoding: bytes, as: UTF8.self)], true)
        } catch {
            // No underlying parser/filesystem text: it can contain somebody's settings or credential.
            throw BackendAccountFailure("Claude's private launch settings could not be prepared. Its saved settings were left alone.")
        }
    }

    /// `automatic` means an explicit Auto choice, never an inferred/default mode. Nil means no write.
    /// A refusal returns one fixed log line without file contents or underlying error/credential text.
    @discardableResult
    public static func ensureOnboarded(configDirectory: String?, home: String, selectedFolder: String? = nil,
                                      theme: String = "dark", automatic: Bool = false) -> String? {
        guard permitsTestPreparation(configDirectory: configDirectory, home: home,
            testProcess: BackendRemoteInputMark.inTestProcess(), realHome: NSHomeDirectory()) else {
            return "Claude Code setup was left alone: a test must use its own pretend home."
        }
        let file = configFile(configDirectory: configDirectory, home: home)
        let ownFolder = configDirectory.map { !$0.isEmpty } ?? false
        do {
            guard themes.contains(theme) || theme.hasPrefix("custom:") && theme.count > "custom:".count else { throw EditFailure.invalid }
            let folder = try selectedFolder.map(projectKey)
            let config = try update(file, home: home, create: ownFolder) { bytes in
                var edited = try JSONEdit.set(bytes, path: [key], value: Array("true".utf8))
                let saved = try JSONEdit.value(edited, name: "theme")
                let savedTheme = try saved.map(JSONEdit.string) ?? ""
                // Keep an existing preference, including custom and future themes. Only fill a missing,
                // empty or non-string value, as the Windows preparation does.
                if savedTheme.isEmpty {
                    edited = try JSONEdit.set(edited, path: ["theme"], value: try JSONEdit.quoted(theme))
                }
                if let folder {
                    edited = try JSONEdit.set(edited, path: ["projects", folder, "hasTrustDialogAccepted"], value: Array("true".utf8))
                }
                return edited
            }
            var settings = false
            // Native Claude 2.1.355 otherwise stops at its fullscreen-renderer offer, even after
            // onboarding/trust. Use its documented classic renderer only when no choice is saved;
            // explicit settings/launch environment still take precedence. Never create personal settings.
            if ownFolder {
                settings = try update(file.deletingLastPathComponent().appendingPathComponent("settings.json"), home: home, create: true) {
                    var edited = $0
                    if try JSONEdit.value(edited, name: "tui") == nil {
                        edited = try JSONEdit.set(edited, path: ["tui"], value: try JSONEdit.quoted("default"))
                    }
                    if automatic { edited = try JSONEdit.set(edited, path: ["skipAutoPermissionPrompt"], value: Array("true".utf8)) }
                    return edited
                }
            }
            return config || settings ? "Claude Code setup prepared for this session; unrelated settings and permission modes kept." : nil
        } catch let failure as EditFailure {
            return "Claude Code setup may still ask: " + failure.reason + "; that file was left alone."
        } catch {
            return "Claude Code setup may still ask: the file could not be read or safely updated; that file was left alone."
        }
    }

    private enum EditFailure: Error {
        case invalid, unsafePath, locked, changed
        var reason: String {
            switch self {
            case .invalid: "the settings could not be read as unambiguous JSON"
            case .unsafePath: "the settings path is not a regular file in a plain folder"
            case .locked: "Claude Code is writing the settings"
            case .changed: "the settings changed during preparation"
            }
        }
    }

    @discardableResult
    private static func plainPath(_ requested: URL, home: String) throws -> URL {
        // Fail closed on parent traversal before Foundation can hide a folder link. The app's own
        // account-folder construction never needs it. Walk the supplied components in order.
        guard requested.path.hasPrefix("/"), !requested.path.contains("\0"),
              !requested.path.split(separator: "/").contains("..") else { throw EditFailure.unsafePath }
        let target = ArrivalNativeSystemPath.behindOwnFolder(requested.path, home: home)
        let components = target.split(separator: "/")
        var path = ""
        for (index, component) in components.enumerated() {
            path += "/" + String(component)
            var status = stat()
            if lstat(path, &status) == 0 {
                let kind = status.st_mode & mode_t(S_IFMT)
                // Only these exact root aliases are allowed; a link below either is still refused.
                let systemAlias = index == 0 && (path == "/tmp" || path == "/var") && kind == mode_t(S_IFLNK)
                guard systemAlias || kind == mode_t(index == components.count - 1 ? S_IFREG : S_IFDIR) else { throw EditFailure.unsafePath }
            } else if errno != ENOENT { throw EditFailure.unsafePath }
        }
        return target == requested.path ? requested : URL(fileURLWithPath: target)
    }

    private static func update(_ requestedFile: URL, home: String, create: Bool, change: ([UInt8]) throws -> [UInt8]) throws -> Bool {
        let manager = FileManager.default
        let file = try plainPath(requestedFile, home: home)
        guard !manager.fileExists(atPath: file.path + ".lock") else { throw EditFailure.locked }
        let exists = manager.fileExists(atPath: file.path)
        guard exists || create else { return false }
        let before = exists ? try manager.attributesOfItem(atPath: file.path) : nil
        if let before {
            guard let size = (before[.size] as? NSNumber)?.intValue, size <= 32 * 1024 * 1024,
                  ((before[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o444 != 0 else { throw EditFailure.invalid }
        }
        let data: Data
        if exists {
            guard let bytes = try BackendAccountFiles.boundedRead(file, maximum: 32 * 1024 * 1024) else { throw EditFailure.changed }
            data = bytes
        } else { data = Data("{}".utf8) }
        guard data.count <= 32 * 1024 * 1024,
              (try JSONSerialization.jsonObject(with: data)) is [String: Any] else { throw EditFailure.invalid }
        let edited = Data(try change(Array(data)))
        guard edited != data else { return false }
        guard (try JSONSerialization.jsonObject(with: edited)) is [String: Any] else { throw EditFailure.invalid }
        if !exists { try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        try plainPath(file, home: home)
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).td-\(UUID().uuidString)")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            do { try manager.removeItem(at: temporary) }
            catch { if manager.fileExists(atPath: temporary.path) { NSLog("[claude first run] Temporary settings cleanup failed.") } }
        }
        try output.write(contentsOf: edited)
        if before != nil {
            // Keep ACLs and extended attributes too. Replacing an OAuth-bearing config with mode bits
            // alone must not discard a more restrictive access rule on the person's original file.
            let original = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard original >= 0 else { throw EditFailure.changed }
            defer { Darwin.close(original) }
            guard fcopyfile(original, descriptor, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        }
        let mode = (before?[.posixPermissions] as? NSNumber)?.intValue ?? 0o600
        guard fchmod(descriptor, mode_t(mode)) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        try output.synchronize()
        try output.close()
        try plainPath(file, home: home)
        guard !manager.fileExists(atPath: file.path + ".lock") else { throw EditFailure.locked }
        if let before {
            let now = try manager.attributesOfItem(atPath: file.path)
            guard (now[.systemFileNumber] as? NSNumber) == (before[.systemFileNumber] as? NSNumber),
                  (now[.modificationDate] as? Date) == (before[.modificationDate] as? Date),
                  (now[.posixPermissions] as? NSNumber) == (before[.posixPermissions] as? NSNumber),
                  try BackendAccountFiles.boundedRead(file, maximum: 32 * 1024 * 1024) == data else { throw EditFailure.changed }
            guard rename(temporary.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } else {
            // Atomic create-if-absent: a concurrent Claude write must not be replaced by a fresh file.
            guard link(temporary.path, file.path) == 0 else { throw EditFailure.changed }
        }
        return true
    }

    /// JSONSerialization validates input but never serializes the existing object back out. Only path
    /// values and inserted names are encoded. Duplicate names on an edited path are refused.
    private enum JSONEdit {
        struct Member { let name: String; let value: Range<Int> }
        static func quoted(_ value: String) throws -> [UInt8] {
            Array(try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
        }
        static func string(_ bytes: [UInt8]) throws -> String {
            (try JSONSerialization.jsonObject(with: Data(bytes), options: [.fragmentsAllowed])) as? String ?? ""
        }
        static func value(_ bytes: [UInt8], name: String) throws -> [UInt8]? {
            let object = try members(bytes)
            return object.entries.first { $0.name == name }.map { Array(bytes[$0.value]) }
        }
        static func set(_ bytes: [UInt8], path: [String], value: [UInt8]) throws -> [UInt8] {
            guard let name = path.first else { throw EditFailure.invalid }
            let object = try members(bytes)
            let found = object.entries.first { $0.name == name }
            var replacement = value
            if path.count > 1 {
                replacement = try set(found.map { Array(bytes[$0.value]) } ?? Array("{}".utf8), path: Array(path.dropFirst()), value: value)
            }
            if let found {
                if Array(bytes[found.value]) == replacement { return bytes }
                return Array(bytes[..<found.value.lowerBound]) + replacement + Array(bytes[found.value.upperBound...])
            }
            let addition = Array((object.entries.isEmpty ? "\n  " : ",\n  ").utf8) + (try quoted(name)) + Array(": ".utf8) + replacement + [10]
            return Array(bytes[..<object.close]) + addition + Array(bytes[object.close...])
        }
        static func members(_ bytes: [UInt8]) throws -> (entries: [Member], close: Int) {
            var index = 0
            space(bytes, &index)
            guard index < bytes.count, bytes[index] == 123 else { throw EditFailure.invalid }
            index += 1
            var entries: [Member] = [], names = Set<String>()
            space(bytes, &index)
            while index < bytes.count, bytes[index] != 125 {
                let start = index
                try skipString(bytes, &index)
                let name = try string(Array(bytes[start..<index]))
                guard names.insert(name).inserted else { throw EditFailure.invalid }
                space(bytes, &index)
                guard index < bytes.count, bytes[index] == 58 else { throw EditFailure.invalid }
                index += 1; space(bytes, &index)
                let first = index
                try skipValue(bytes, &index)
                entries.append(Member(name: name, value: first..<index))
                space(bytes, &index)
                if index < bytes.count, bytes[index] == 44 { index += 1; space(bytes, &index) }
                else { break }
            }
            guard index < bytes.count, bytes[index] == 125 else { throw EditFailure.invalid }
            return (entries, index)
        }
        static func space(_ bytes: [UInt8], _ index: inout Int) {
            while index < bytes.count, [UInt8(32), 9, 10, 13].contains(bytes[index]) { index += 1 }
        }
        static func skipString(_ bytes: [UInt8], _ index: inout Int) throws {
            guard index < bytes.count, bytes[index] == 34 else { throw EditFailure.invalid }
            index += 1
            while index < bytes.count {
                let byte = bytes[index]; index += 1
                if byte == 34 { return }
                if byte == 92 { index += 1 }
            }
            throw EditFailure.invalid
        }
        static func skipValue(_ bytes: [UInt8], _ index: inout Int) throws {
            guard index < bytes.count else { throw EditFailure.invalid }
            if bytes[index] == 34 { try skipString(bytes, &index); return }
            if bytes[index] == 123 || bytes[index] == 91 {
                var stack: [UInt8] = [bytes[index] == 123 ? 125 : 93]
                index += 1
                while index < bytes.count {
                    let byte = bytes[index]
                    if byte == 34 { try skipString(bytes, &index); continue }
                    if byte == 123 || byte == 91 { stack.append(byte == 123 ? 125 : 93) }
                    else if byte == 125 || byte == 93 {
                        guard stack.last == byte else { throw EditFailure.invalid }
                        stack.removeLast()
                        if stack.isEmpty { index += 1; return }
                    }
                    index += 1
                }
                throw EditFailure.invalid
            }
            let first = index
            while index < bytes.count, ![UInt8(32), 9, 10, 13, 44, 125, 93].contains(bytes[index]) { index += 1 }
            guard index > first else { throw EditFailure.invalid }
        }
    }
}
