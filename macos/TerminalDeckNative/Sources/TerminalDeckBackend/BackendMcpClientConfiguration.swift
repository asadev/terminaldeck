import Darwin
import Foundation
import TerminalDeckNativeCore

/// Ordered wire values reuse the existing bridge codec rather than round-trip
/// another application's configuration through a lossy Codable model.
enum BackendMcpClientValue {
    static func text(_ value: NativeRPCValue) -> String { (value.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    static func strings(_ values: [String]) -> NativeRPCValue { .array(values.map(NativeRPCValue.string)) }
    static func optional(_ text: String?) -> NativeRPCValue { text.map(NativeRPCValue.string) ?? .null }
    static func jsString(_ value: NativeRPCValue) -> String {
        switch value {
        case .string(let text): return text
        case .number(let n): return OrderedJSON.jsNumber(n)
        case .bool(let b): return b ? "true" : "false"
        case .null: return "null"
        case .missing: return "undefined"
        case .array(let a): return a.map { $0.isNullish ? "" : jsString($0) }.joined(separator: ",")
        default: return "[object Object]"
        }
    }
    static func failure(_ message: String) -> NativeRPCValue { result(false, message) }
    static func result(_ ok: Bool, _ message: String) -> NativeRPCValue { .object([.init("ok", .bool(ok)), .init("message", .string(message))]) }
    static func error(_ message: String) -> NativeRPCError { .init(code: "mcp", message: message) }
}

/// The MCP servers last read from a settings file, in memory only, valid for exactly that version of the file.
private final class CloudDefinitionsRead: @unchecked Sendable {
    /// Which file this is and when it last changed; any write, replacement or restored date changes it.
    struct Mark: Equatable {
        let device: Int32, inode: UInt64, size: Int64, changed: [Int]
        init?(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = info.st_dev; inode = info.st_ino; size = info.st_size
            changed = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }
    }
    static let shared = CloudDefinitionsRead()
    private let lock = NSLock()
    private var kept: [String: (mark: Mark, value: NativeRPCValue)] = [:]
    func value(_ key: String, _ mark: Mark) -> NativeRPCValue? {
        lock.withLock { kept[key].flatMap { $0.mark == mark ? $0.value : nil } }
    }
    func keep(_ key: String, _ mark: Mark, _ value: NativeRPCValue) {
        lock.withLock {
            if kept.count >= 64, kept[key] == nil { kept.removeAll() }
            kept[key] = (mark, value)
        }
    }
}

public struct BackendMcpClientConfiguration: Sendable {
    public let home: String
    public let environment: [String: String]
    public init(home: String, environment: [String: String]) { self.home = home; self.environment = environment }

    public var claudeJSONPath: String {
        let override = (environment["CLAUDE_CONFIG_DIR"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(fileURLWithPath: override.isEmpty ? home : override).appendingPathComponent(".claude.json").path
    }
    public var claudeSettingsDirectory: String {
        let override = (environment["CLAUDE_CONFIG_DIR"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return override.isEmpty ? URL(fileURLWithPath: home).appendingPathComponent(".claude").path : override
    }
    public static func projectPath(_ value: NativeRPCValue) throws -> String? {
        guard let path = value.string, !path.isEmpty else { return nil }
        guard path.hasPrefix("/") else { throw BackendMcpClientValue.error("mcp: a project path must be absolute") }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }
    /// Claude Code keeps every project's history in ~/.claude.json, so long-time users pass 4 MB; under the old 4 MB bound
    /// their servers silently vanished. The bound only guards against a runaway file.
    static let maximumConfigBytes = 64 * 1024 * 1024
    public static func readJSON(_ path: String) -> NativeRPCValue {
        let url = URL(fileURLWithPath: path)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), info.isRegularFile == true,
              (info.fileSize ?? Int.max) <= maximumConfigBytes, let bytes = try? Data(contentsOf: url),
              let json = try? NativeRPCValue.parseJSON(bytes, maximumBytes: maximumConfigBytes) else { return .null }
        return json
    }
    public static func expand(_ value: String, environment: [String: String]) -> String {
        let regex = try! NSRegularExpression(pattern: #"\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}"#)
        var output = value
        for match in regex.matches(in: value, range: NSRange(value.startIndex..., in: value)).reversed() {
            guard let whole = Range(match.range, in: output), let nameRange = Range(match.range(at: 1), in: value) else { continue }
            let found = environment[String(value[nameRange])]
            let fallback = Range(match.range(at: 2), in: value).map { String(value[$0]) }
            output.replaceSubrange(whole, with: found.flatMap { $0.isEmpty ? nil : $0 } ?? fallback ?? String(value[Range(match.range, in: value)!]))
        }
        return output
    }
    /// `asSaved`: the record exactly as the file has it, for writing it back (an edit, its restore, the Store's Edit form,
    /// a shared definition): `${VAR}` stays as written, because expanded it would put the variable's secret into the
    /// file in plain text, and an HTTP or SSE server keeps its headers so a failed edit can put them back. Every other
    /// reader gets the values expanded, as a launch needs them, and no headers.
    public static func parse(name: String, raw: NativeRPCValue, scope: String, source: String, environment: [String: String], asSaved: Bool = false) -> NativeRPCValue? {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, raw.fields != nil else { return nil }
        let declared = (raw["type"].string ?? "").lowercased()
        let commandText = BackendMcpClientValue.text(raw["command"]), urlText = BackendMcpClientValue.text(raw["url"])
        let transport = ["stdio", "http", "sse"].contains(declared) ? declared : !commandText.isEmpty ? "stdio" : !urlText.isEmpty ? "http" : ""
        guard !transport.isEmpty, transport == "stdio" ? !commandText.isEmpty : !urlText.isEmpty else { return nil }
        let value: (String) -> String = asSaved ? { $0 } : { expand($0, environment: environment) }
        let args = (raw["args"].elements ?? []).compactMap { item -> String? in
            guard item.string != nil || item.number != nil else { return nil }
            return value(BackendMcpClientValue.jsString(item))
        }
        let env: [NativeRPCValue.Field] = (raw["env"].fields ?? []).compactMap { field in
            guard field.value.string != nil || field.value.number != nil || field.value.bool != nil else { return nil }
            return .init(field.key, .string(value(BackendMcpClientValue.jsString(field.value))))
        }
        let cwd = BackendMcpClientValue.text(raw["cwd"])
        let record = NativeRPCValue.object([
            .init("id", .string(scope + ":" + name)), .init("name", .string(name)), .init("scope", .string(scope)), .init("transport", .string(transport)),
            .init("command", commandText.isEmpty ? .null : .string(value(commandText))), .init("args", BackendMcpClientValue.strings(args)),
            .init("env", .object(env)), .init("cwd", cwd.isEmpty ? .null : .string(value(cwd))),
            .init("url", urlText.isEmpty ? .null : .string(urlText)), .init("source", .string(source)), .init("enabled", .bool(true)), .init("disabledReason", .null),
            .init("unsupported", transport == "stdio" ? .null : .string("Claude Code dials \(transport.uppercased()) servers itself, so this panel cannot inspect it."))
        ])
        guard asSaved, transport != "stdio" else { return record }
        return record.setting("headers", .object((raw["headers"].fields ?? []).compactMap { field in field.value.string.map { .init(field.key, .string($0)) } }))
    }
    public static func collect(claude: NativeRPCValue, settings: NativeRPCValue, projectJSON: NativeRPCValue, projectPath: String?, claudePath: String, projectFile: String?, environment: [String: String], asSaved: Bool = false) -> [NativeRPCValue] {
        let project = projectPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let local = project.map { claude["projects"][$0] } ?? .null
        let gates = projectGates(claude: claude, settings: settings, projectPath: project)
        var groups: [[NativeRPCValue]] = []
        for (scope, map, source) in [("user", claude["mcpServers"], claudePath), ("project", projectJSON["mcpServers"], projectFile ?? ""), ("local", local["mcpServers"], claudePath)] {
            if scope == "project" && projectFile == nil { continue }
            let servers = parseMap(map, scope: scope, source: source, environment: environment, asSaved: asSaved)
            groups.append(scope == "project" ? applyProjectGates(servers, gates: gates) : servers)
        }
        return mergeByPrecedence(groups)
    }
    public static func parseMap(_ raw: NativeRPCValue, scope: String, source: String, environment: [String: String], asSaved: Bool = false) -> [NativeRPCValue] {
        (raw.fields ?? []).compactMap { parse(name: $0.key, raw: $0.value, scope: scope, source: source, environment: environment, asSaved: asSaved) }
    }
    public static func projectGates(claude: NativeRPCValue, settings: NativeRPCValue, projectPath: String?) -> NativeRPCValue {
        let local = projectPath.map { claude["projects"][URL(fileURLWithPath: $0).standardizedFileURL.path] } ?? .null
        let sources = [settings, local]
        return .object([.init("enabled", .array(sources.flatMap { $0["enabledMcpjsonServers"].elements ?? [] }.filter { $0.string != nil })),
            .init("disabled", .array(sources.flatMap { $0["disabledMcpjsonServers"].elements ?? [] }.filter { $0.string != nil })), .init("enableAll", .bool(sources.contains { $0["enableAllProjectMcpServers"].bool == true }))])
    }
    public static func applyProjectGates(_ servers: [NativeRPCValue], gates: NativeRPCValue) -> [NativeRPCValue] {
        let enabled = Set((gates["enabled"].elements ?? []).compactMap(\.string)), disabled = Set((gates["disabled"].elements ?? []).compactMap(\.string))
        return servers.map { server in
            guard server["scope"].string == "project" else { return server }; let name = server["name"].string ?? ""
            let why = disabled.contains(name) ? "Rejected for this project in Claude Code." : !enabled.contains(name) && gates["enableAll"].bool != true ? "Not approved for this project yet." : nil
            return why.map { server.setting("enabled", .bool(false)).setting("disabledReason", .string($0)) } ?? server
        }
    }
    public static func mergeByPrecedence(_ groups: [[NativeRPCValue]]) -> [NativeRPCValue] {
        var byName: [String: NativeRPCValue] = [:]
        for group in groups { for server in group { if let name = server["name"].string { byName[name] = server } } }
        return byName.keys.sorted { $0.localizedCompare($1) == .orderedAscending }.compactMap { byName[$0] }
    }
    /// `asSaved`: see `parse`. Only what writes a server back (or shares it) asks for it.
    public func load(project: String?, asSaved: Bool = false) -> [NativeRPCValue] {
        let file = project.map { URL(fileURLWithPath: $0).appendingPathComponent(".mcp.json").path }
        return Self.collect(claude: Self.readJSON(claudeJSONPath), settings: Self.readJSON(URL(fileURLWithPath: claudeSettingsDirectory).appendingPathComponent("settings.json").path),
            projectJSON: file.map(Self.readJSON) ?? .null, projectPath: project, claudePath: claudeJSONPath, projectFile: file, environment: environment, asSaved: asSaved)
    }
    /// Cloud exports only raw logical MCP definitions. Unknown fields remain encrypted;
    /// variables are not expanded and no other provider-home field is included.
    public func cloudDefinitions(scope: String, project: String?) throws -> NativeRPCValue {
        try cloudDefinitionsRead(scope: scope, project: project) ?? .object([])
    }
    /// Review fix 4: as `cloudDefinitions`, but nil when the settings file is MISSING (cannot tell what he removed).
    /// A file that exists and is valid but has no list (or an empty one) is a real empty list; an unreadable or
    /// invalid file throws.
    public func cloudDefinitionsRead(scope: String, project: String?) throws -> NativeRPCValue? {
        let path: String
        switch scope {
        case "user", "local": path = claudeJSONPath
        case "project":
            guard let project else { throw CloudFailure.invalidRequest }
            path = URL(fileURLWithPath: project).appendingPathComponent(".mcp.json").path
        default: throw CloudFailure.invalidRequest
        }
        // A large settings file is read and parsed once per version of it, not at every question about one server.
        let key = [scope, project ?? "", path].joined(separator: "\u{0}"), before = CloudDefinitionsRead.Mark(path)
        if let before, let kept = CloudDefinitionsRead.shared.value(key, before) { return kept }
        guard let data = try BackendAccountFiles.boundedRead(URL(fileURLWithPath: path), maximum: Self.maximumConfigBytes) else { return nil }
        let root = try NativeRPCValue.parseJSON(data, maximumBytes: Self.maximumConfigBytes)
        guard root.fields != nil else { throw CloudFailure.invalidRequest }
        let answer = try Self.cloudDefinitions(root, scope: scope, project: project)
        // Kept only when the file did not move while it was read.
        if let before, CloudDefinitionsRead.Mark(path) == before { CloudDefinitionsRead.shared.keep(key, before, answer) }
        return answer
    }
    private static func cloudDefinitions(_ root: NativeRPCValue, scope: String, project: String?) throws -> NativeRPCValue {
        let definitions: NativeRPCValue
        if scope == "local" {
            guard let project else { throw CloudFailure.invalidRequest }
            definitions = root["projects"][project]["mcpServers"]
        } else { definitions = root["mcpServers"] }
        if definitions == .missing { return .object([]) }
        guard definitions.fields != nil else { throw CloudFailure.invalidRequest }
        return definitions
    }
    /// Add-only import into a person's own project file `<project>/.mcp.json`.
    /// User and local servers live in Claude Code's `~/.claude.json`, which this
    /// app never writes: those go through `claude mcp add-json`
    /// (BackendCloudSecretsClaudeMCP). Unknown fields, variables and every
    /// unrelated entry are preserved; an existing name is never replaced. The
    /// file is re-read immediately before the atomic replace; if it changed,
    /// the merge reruns on the new content (3 attempts), then the item waits.
    public func cloudMergeProjectDefinition(name: String, definition: CloudValue, project: String,
                                            requireWriter: @Sendable () throws -> Void,
                                            beforeReplace: () throws -> Void = {}) throws -> CloudApplyStatus {
        try requireWriter()
        guard !name.isEmpty, name.utf8.count <= 512, !name.contains(where: \.isNewline), definition.raw.fields != nil,
              project.hasPrefix("/") else { throw CloudFailure.invalidRequest }
        let path = URL(fileURLWithPath: project).appendingPathComponent(".mcp.json")
        let lease = try BackendCloudSecretsFolderLock(folder: path.deletingLastPathComponent())
        defer { withExtendedLifetime(lease) {} }
        // Under our folder lock: remove copies a crashed earlier attempt left.
        BackendCloudSecretsProjectFile.sweep(path)
        for _ in 0..<3 {
            let before = try BackendAccountFiles.boundedRead(path, maximum: Self.maximumConfigBytes)
            let root = try before.map { try NativeRPCValue.parseJSON($0, maximumBytes: Self.maximumConfigBytes) } ?? .object([])
            guard root.fields != nil else { throw CloudFailure.invalidRequest }
            var definitions = root["mcpServers"]
            if definitions == .missing { definitions = .object([]) }
            guard definitions.fields != nil else { throw CloudFailure.invalidRequest }
            if definitions[name] != .missing {
                return try CloudSecretsCanonical.encode(CloudValue(definitions[name])) == CloudSecretsCanonical.encode(definition) ? .alreadyPresent : .keptBoth
            }
            let replacement = try root.setting("mcpServers", definitions.setting(name, definition.raw)).encodedJSON(pretty: true)
            guard replacement.count <= Self.maximumConfigBytes else { throw CloudFailure.invalidRequest }
            guard try BackendCloudSecretsProjectFile.replace(path, expected: before, with: replacement, beforeReplace: {
                try requireWriter()
                try beforeReplace()
            }) else { continue }
            guard try CloudSecretsCanonical.encode(CloudValue(cloudDefinitions(scope: "project", project: project)[name])) == CloudSecretsCanonical.encode(definition) else { continue }
            return .applied
        }
        throw BackendCloudSecretsWaiting(reason: "This project's .mcp.json kept changing while the MCP server was being added. It will be tried again.")
    }
    public func find(id: NativeRPCValue, project: String?) throws -> NativeRPCValue {
        guard let name = id.string, !name.isEmpty else { throw BackendMcpClientValue.error("mcp: a server id is required") }
        guard let server = load(project: project).first(where: { $0["id"].string == name }) else { throw BackendMcpClientValue.error("mcp: no configured server with id \(name)") }
        return server
    }
    public static func configured(_ server: NativeRPCValue) -> BackendMcpClientConfigured {
        let transport = McpAddTransport(rawValue: server["transport"].string ?? "") ?? .stdio
        let command = transport == .stdio ? BackendMcpClientCommands.quoteArgv(([server["command"].string ?? ""] + (server["args"].elements ?? []).compactMap(\.string)).filter { !$0.isEmpty }) : server["url"].string ?? ""
        return .init(name: server["name"].string ?? "", scope: server["scope"].string ?? "user", command: command, transport: transport, envKeys: (server["env"].fields ?? []).map(\.key).sorted())
    }
}

/// Deliberately has no slot for secret values: custom rows and exports accept only this type.
public struct BackendMcpClientConfigured: Sendable {
    public let name: String; public let scope: String; public let command: String; public let transport: McpAddTransport; public let envKeys: [String]
    public init(name: String, scope: String, command: String, transport: McpAddTransport = .stdio, envKeys: [String] = []) {
        self.name = name; self.scope = scope; self.command = command; self.transport = transport; self.envKeys = envKeys
    }
}
