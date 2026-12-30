import Foundation
import TerminalDeckNativeCore

/// Catalogue metadata is a view of the same tool, not a second specification.
public typealias BackendDeckCoreCatalogueMetadata = BackendMCPTool

public extension BackendMCPTool {
    /// These routes had no ordinary-key entry in 0.23.6. Legacy routes that
    /// gained an owner branch keep their existing audience and use the same
    /// connected-assistant proof at the branch.
    var effectiveKeyGrant: String? { Self.releaseKeyGrant(for: id) ?? keyGrant }

    static func releaseKeyGrant(for id: String) -> String? {
        switch id {
        case "ai_apps.change":
            return "owner-only"
        // 26 Dec: a command line and the session host belong to a key that may do everything; lower keys do not see them.
        case "commands.run", "developer.session_host_restart":
            return "full-control"
        case "lead.ask", "lead.answer", "inbox.read", "plugins.change", "plugins.manage", "memory.briefing":
            return "agent-door"
        case _ where id.hasPrefix("cloud.arrival.") || id.hasPrefix("cloud.browser.arrival."):
            return "agent-door"
        default: return nil
        }
    }

    static func permitsAgentDoorBranch(_ caller: BackendDeckCoreSecurityCaller) -> Bool {
        caller.standsInForHoot
    }

    static func leadNotificationRequiresAgentDoor(_ event: NativeRPCValue) -> Bool {
        !event["ticket"].isNullish || event["type"].string == "stuck"
    }

    func permitsKeyGrant(_ caller: BackendDeckCoreSecurityCaller) -> Bool {
        guard caller.kind == .key else { return true }
        switch effectiveKeyGrant {
        case nil: return true
        case "tasks": return caller.tasks
        case "agent-door": return Self.permitsAgentDoorBranch(caller)
        case "full-control": return caller.isFullControlKey
        default: return false
        }
    }

    var advertisedValue: NativeRPCValue {
        BackendDeckCoreCatalogueRules.object([
            ("name", .string(tool.wireName)), ("title", .string(title)), ("description", .string(tool.description)),
            ("inputSchema", tool.inputSchema), ("annotations", BackendDeckCoreCatalogueRules.object([
                ("title", .string(title)), ("readOnlyHint", .bool(tool.tier == .read)),
                ("destructiveHint", .bool(tool.tier == .alter)), ("openWorldHint", .bool(false))
            ] + (Self.safeToRepeat.contains(tool.id) ? [("idempotentHint", .bool(true))] : [])))
        ])
    }
    /// Tools that change something, where the same call again changes nothing more. Not devices.open: with create it
    /// makes another simulator every time.
    static let safeToRepeat: Set<String> = ["devices.shutdown", "sessions.rename", "sessions.stop", "browser.close",
        "windows.pop_out", "windows.dock", "dev.servers_start", "projects.add", "projects.remove", "git.init", "settings.write", "dashboard.layout_set"]
    /// Listed as reading, because looking is what they mostly do; other arguments of the same tool change something.
    static let alsoChanges: Set<String> = ["sessions.chat", "chats.queue", "sessions.conversations", "sessions.chat_organize",
        "sessions.chat_children", "sessions.chat_diffs", "sessions.chat_provider", "sessions.chat_fork", "sessions.chat_library",
        "sessions.chat_feature", "sessions.chat_terminal", "sessions.held", "sessions.account", "browser.scraping"]
    /// What this caller is shown: an access key's own AI decides by these marks whether it asks its person first, so
    /// they say what a call can do for this key. Only a key is told that the browser reaches the open web: a Codex session
    /// on this Mac would begin to ask its person before every browser step.
    func advertisedValue(to caller: BackendDeckCoreSecurityCaller) -> NativeRPCValue {
        var value = advertisedValue
        if caller.kind == .key, tool.id.hasPrefix("browser.") { value = value.setting("annotations", value["annotations"].setting("openWorldHint", .bool(true))) }
        guard id == BackendDeckCoreCatalogueDescribe.runID || caller.kind == .key && tool.tier == .read && Self.alsoChanges.contains(id) else { return value }
        return value.setting("annotations", value["annotations"]
            .setting("readOnlyHint", .bool(!caller.tiers.contains(.act) && !caller.tiers.contains(.alter)))
            .setting("destructiveHint", .bool(id == BackendDeckCoreCatalogueDescribe.runID && caller.tiers.contains(.alter))))
    }
    func visible(to granted: Set<String>?, caller: BackendDeckCoreSecurityCaller) -> Bool {
        if audience == "keys" && caller.kind != .key { return false }
        if audience == "copilot" && caller.kind == .key && !caller.standsInForHoot { return false }
        if !permitsKeyGrant(caller) { return false }
        return granted == nil || granted!.contains(tool.id) || granted!.contains(tool.wireName) || aliases.contains { granted!.contains($0) }
    }
    /// `hootLevel`: a Full-control key that stands in for Hoot (Hoot's own tools are shown to it). `compact` (16 Dec,
    /// Duet item 5): only `BackendDeckCoreCatalogueDescribe.compactListed` stays listed; every other tool is held behind
    /// tools_describe + tools_run, where it still runs exactly as before.
    /// `daily` (26 Dec): a key with Full control, whose client sees the daily tools themselves, each with its own mark.
    func asListed(keyCaller: Bool, hootLevel: Bool = false, compact: Bool = false, daily: Bool = false) -> Self? {
        guard BackendUIGMemoryDiscovery.showsTool(tool) else { return nil }
        // Where tools_run itself only looks, or the list is the old one, a second runner would say nothing new.
        if tool.id == BackendDeckCoreCatalogueDescribe.lookID && !(compact || daily) { return nil }
        if audience == "keys" && !keyCaller || audience == "copilot" && keyCaller && !hootLevel { return nil }
        if keyCaller && tool.id == DeckMemoryBriefing.toolID { return Self(tool: tool, title: title, aliases: aliases, index: nil, audience: audience, keyIndex: nil, keyGrant: keyGrant) }
        var held = index ?? (keyCaller ? keyIndex : nil)
        if compact {
            held = BackendDeckCoreCatalogueDescribe.compactListed(tool.wireName) ? nil : (title.isEmpty ? tool.wireName : title)
        } else if daily, BackendDeckCoreCatalogueDescribe.dailyNames.contains(tool.wireName) { held = nil }
        return Self(tool: tool, title: title, aliases: aliases, index: held,
                    audience: audience, keyIndex: keyIndex, keyGrant: keyGrant)
    }
    func advertised(to caller: BackendDeckCoreSecurityCaller) throws -> Self {
        guard caller.kind == .key else { return self }
        let schema = BackendDeckCoreKeyArguments.added(to: tool.inputSchema, tool: id)
        if schema != tool.inputSchema { return try replacing(description, schema: schema) }
        guard !Self.permitsAgentDoorBranch(caller) else { return self }
        switch id {
        case "notifications.wait":
            return try replacingDescription(description.replacingOccurrences(of: "leads you asked that look stuck (checked when you call); ", with: ""))
        case "notifications.list":
            return try replacingDescription(description.replacingOccurrences(of: " Also checks leads you asked for repeated tool calls and queues stuck news.", with: ""))
        default: return self
        }
    }

    func replacingDescription(_ description: String) throws -> Self { try replacing(description, schema: tool.inputSchema) }
    private func replacing(_ description: String, schema: NativeRPCValue) throws -> Self {
        let replacement = try BackendMCPTool(id: tool.id, wireName: tool.wireName, description: description,
            inputSchema: schema, tier: tool.tier, advertised: tool.advertised, implementation: tool.implementation)
        return Self(tool: replacement, title: title, aliases: aliases, index: index, audience: audience, keyIndex: keyIndex, keyGrant: keyGrant)
    }
}

public struct BackendDeckCoreCatalogueCost: Sendable, Equatable {
    public let tools: Int
    public let chars: Int
    public let tokens: Int
    public let overBudget: Bool
    public var wireValue: NativeRPCValue {
        BackendDeckCoreCatalogueRules.object([("tools", .number(Double(tools))), ("chars", .number(Double(chars))),
            ("tokens", .number(Double(tokens))), ("overBudget", .bool(overBudget))])
    }
    public static func measure(_ tools: [BackendDeckCoreCatalogueMetadata]) -> Self {
        let payload = NativeRPCValue.object([.init("tools", .array(tools.map(\.advertisedValue)))]).compact
        let tokens = BackendDeckCoreCatalogueRules.estimateTokens(payload)
        return Self(tools: tools.count, chars: payload.utf16.count, tokens: tokens,
            overBudget: tools.count > BackendDeckCoreCatalogueRules.maxCatalogueTools || tokens > BackendDeckCoreCatalogueRules.maxCatalogueTokens)
    }
}

/// Alias resolution uses the same metadata describe returns, including late tool areas.
public struct BackendDeckCoreCatalogueRegistry: Sendable {
    public let metadata: [BackendDeckCoreCatalogueMetadata]
    public init(metadata: [BackendDeckCoreCatalogueMetadata]) throws {
        var seen = Set<String>()
        for spec in metadata {
            for name in [spec.tool.id, spec.tool.wireName] + spec.aliases {
                guard seen.insert(name).inserted else { throw NativeRPCError.invalidArguments("duplicate tool name: \(name)") }
            }
        }
        self.metadata = metadata
    }
    public func resolve(_ name: String) -> BackendDeckCoreCatalogueMetadata? {
        metadata.first { $0.tool.id == name || $0.tool.wireName == name || $0.aliases.contains(name) }
    }
    public func listing(granted: Set<String>? = nil, caller: BackendDeckCoreSecurityCaller = .local) throws -> [BackendDeckCoreCatalogueMetadata] {
        try BackendDeckCoreCatalogueDescribe.advertised(try metadata.filter { $0.visible(to: granted, caller: caller) }.map { try $0.advertised(to: caller) }, run: BackendDeckCoreCatalogueDescribe.needsRunner(caller), keyCaller: caller.kind == .key, runOnlyWithHeld: caller.kind == .session,
            hootLevel: caller.standsInForHoot, compact: caller.compactList, daily: caller.isFullControlKey)
    }
}

public struct BackendDeckCoreCatalogueBundle: Sendable {
    public let metadata: [BackendDeckCoreCatalogueMetadata]
    public let policies: [BackendDeckCoreSecurityToolPolicy]
    public init(metadata: [BackendDeckCoreCatalogueMetadata], policies: [BackendDeckCoreSecurityToolPolicy]) throws {
        _ = try BackendDeckCoreCatalogueRegistry(metadata: metadata)
        guard Set(metadata.map { $0.tool.id }) == Set(policies.map { $0.tool.id }),
              policies.count == metadata.count else { throw NativeRPCError.invalidArguments("Every catalogue tool needs its real policy and handler.") }
        self.metadata = metadata; self.policies = policies
    }
    /// All area handlers re-enter the supplied central gate. Never register raw policy.run closures.
    public func area(id: String, describeText: String, dispatch: @escaping @Sendable (String, BackendMCPCallContext, NativeRPCValue) async throws -> BackendMCPToolReply) throws -> BackendDeckCoreToolArea {
        var handlers: [String: BackendNativeMCPServer.Handler] = [:]
        for entry in metadata {
            let name = entry.tool.id
            handlers[name] = { context, arguments in try await dispatch(name, context, arguments) }
        }
        return try BackendDeckCoreToolArea(id: id, tools: metadata.map(\.tool), describeText: describeText, handlers: handlers)
    }
}

public struct BackendDeckCoreCatalogueToolArea: Sendable {
    public let id: String
    public let covers: String
    public let prefixes: [String]
}

public enum BackendDeckCoreCatalogueDescribe {
    public static let id = "tools.describe"
    public static let wire = "tools_describe"
    public static let runID = "tools.run"
    public static let runWire = "tools_run"
    /// 26 Dec: the same runner for a key's AI that only wants to look; marked read-only, and it refuses every change.
    public static let lookID = "tools.look"
    public static let lookWire = "tools_look"
    public static let maxNames = 20
    public static let inlineIndexMax = 12
    public static let areas: [BackendDeckCoreCatalogueToolArea] = [
        .init(id: "sessions", covers: "command lines run in a folder with their output and exit code, sessions beyond the listed tools (wait for an answer, keys, the screen, rename, switch account, held sessions), past conversations, projects, files, git, dev servers, the overview and Stays Fixed checks (what worked still works)", prefixes: ["sessions", "commands", "chats", "projects", "files", "git", "dev", "dashboard", "artifacts", "alerts", "log", "tour", "fixed"]),
        // Asad retired Chrome imports/extensions; the native index names the Safari features that remain.
        .init(id: "browser", covers: "the built-in browser beyond the listed verbs: windows, toolbar, downloads, history, profiles, saved logins, site data, sign-in help, scraping, worker profiles and downloading files", prefixes: ["browser", "assets"]),
        .init(id: "machines", covers: "other paired computers and their sessions, servers (apps, deploys, addresses, databases, backups, advanced Docker resources, logs and terminals), who can reach this computer, and GitHub", prefixes: ["machines", "servers", "docker", "apps", "remote", "github"]),
        .init(id: "agents", covers: "the coding agents, their logins, models and controls, their MCP servers and hooks, routines, usage and cost, dictation, setup and readiness checks, the community store, and tasks — your own and CRM tasks — with the task agents", prefixes: ["agents", "accounts", "mcp", "hooks", "routines", "usage", "voice", "setup", "readiness", "store", "tasks", "crm"]),
        .init(id: "knowledge", covers: "what is known about a project and how sure: verified results, claims, decisions, constraints, architecture, what is stale or in conflict — and recording or replacing it", prefixes: ["knowledge"]),
        .init(id: "devices", covers: "iOS Simulators, Android emulators and USB Android phones on this Mac: list, start, shut down, restart, rename, erase or delete, see, tap, swipe, type, buttons, the elements on screen, and what a person marked with Annotate", prefixes: ["devices", "simulators"]),
        .init(id: "memory", covers: "your own memory notes — the ones your agent keeps and reads at the start — searched and read, with their links", prefixes: ["memory"]),
        .init(id: "app", covers: "this app itself: version, logs, diagnostics, updates, settings, notifications, Hoot, clicks in its window, sessions in windows of their own and the monitors, opening links, access requests, and what this tool server covers", prefixes: ["app", "settings", "updates", "notifications", "hoot", "ui", "windows", "links", "tools", "access", "privacy"])
    ]
    /// 16 Dec 2026 (Duet, item 5): what a key made from now on is listed. A name no tool has yet (other lanes add
    /// lead_ask, lead_answer, inbox_read, memory_briefing) is simply not listed; nothing fails.
    public static let compactNames: Set<String> = ["lead_ask", "lead_answer", "inbox_read", "memory_briefing", "memory_search",
        "memory_note_add", "sessions_list", "sessions_send", "sessions_wait", "sessions_result", "commands_run", wire, runWire]
    /// 26 Dec 2026 (Asad: "maximum possibilities for MCP connections"): what an AI that works alone uses every day. A
    /// key with Full control is shown each of them with its own mark instead of behind tools_run, and so is a new key.
    public static let dailyNames: Set<String> = ["devices_list", "devices_open", "devices_open_app", "devices_tree", "devices_find",
        "devices_screenshot", "devices_tap", "devices_swipe", "devices_type", "devices_button", "devices_steps", "commands_run", "sessions_keys",
        "sessions_screen", "sessions_wait", "files_read", "files_find", "files_upload", "browser_page", "browser_open", "browser_read",
        "browser_step", "browser_screenshot", "browser_handover", "browser_close", "browser_feedback", lookWire]
    public static func compactListed(_ wireName: String) -> Bool {
        compactNames.contains(wireName) || dailyNames.contains(wireName) || wireName.hasPrefix("notifications_")
    }
    public static let description = "Call with no arguments to list tool areas, with an area to list its available tools, or with tool names to get their full arguments. Get the full schema for one of the tools listed below. They are real tools you can call; their arguments are fetched here rather than sent on every turn. Ask for the ones you need, then call them."
    public static let areaDescription = "Most of this server’s tools are held back to keep this list short, grouped into the areas below. Call this with an area to list what it has, then with the tool names you want to get their arguments, then call them."
    public static func areaOf(_ id: String) -> String {
        let prefix = id.split(separator: ".", maxSplits: 1).first.map(String.init) ?? id
        return areas.first { $0.prefixes.contains(prefix) }?.id ?? prefix
    }
    public static func covers(_ id: String) -> String { areas.first { $0.id == id }?.covers ?? "the \(id) tools" }
    public static func index(_ behind: [BackendDeckCoreCatalogueMetadata]) -> String {
        BackendUIGMemoryDiscovery.metadata(behind).map { "\($0.tool.wireName) — \($0.index ?? $0.title)" }.joined(separator: "\n")
    }
    public static func areaIndex(_ behind: [BackendDeckCoreCatalogueMetadata]) -> String {
        var counts: [String: Int] = [:]
        for spec in BackendUIGMemoryDiscovery.metadata(behind) { counts[areaOf(spec.tool.id), default: 0] += 1 }
        let order = areas.map(\.id)
        return counts.keys.sorted { a, b in
            let ia = order.firstIndex(of: a) ?? order.count, ib = order.firstIndex(of: b) ?? order.count
            return ia == ib ? a.localizedCompare(b) == .orderedAscending : ia < ib
        }.map { "\($0) — \(covers($0)) (\(counts[$0]!) tools)" }.joined(separator: "\n")
    }
    public static func advertised(_ visible: [BackendDeckCoreCatalogueMetadata], run: Bool = false, keyCaller: Bool? = nil,
                                  runOnlyWithHeld: Bool = false, hootLevel: Bool = false, compact: Bool = false, daily: Bool = false) throws -> [BackendDeckCoreCatalogueMetadata] {
        // Listing the dispatcher does not change caller identity or audience.
        let mine = visible.compactMap { $0.asListed(keyCaller: keyCaller ?? run, hootLevel: hootLevel, compact: compact, daily: daily) }
        let behind = mine.filter { $0.index != nil }
        // A session is shown the runner only when something of its grant is held (nothing to run otherwise).
        let run = run && !(runOnlyWithHeld && behind.isEmpty)
        let full = mine.filter { $0.index == nil && $0.tool.id != id && ($0.tool.id != runID || run) }
        guard !behind.isEmpty else { return compact ? full + mine.filter { $0.tool.id == id } : full }
        guard let describe = mine.first(where: { $0.tool.id == id }) else { return compact ? full : full + behind }
        let how = run ? " Your client can only call listed tools, so call these through tools_run\(full.contains { $0.tool.id == lookID } ? ", or through tools_look when you only look" : "")." : ""
        let text = behind.count > inlineIndexMax ? areaDescription + how + "\n\n" + areaIndex(behind) : describe.tool.description + how + "\n\n" + index(behind)
        return full + [try describe.replacingDescription(text)]
    }
    /// server.ts's actual tools/list mapping, including honest wrapper hints for this key.
    public static func wireListing(metadata: [BackendDeckCoreCatalogueMetadata], caller: BackendDeckCoreSecurityCaller, granted: Set<String>?) throws -> [NativeRPCValue] {
        // Local Hoot's client needs the existing runner before its lease binds.
        // Keep local/Hoot audience rules separate from key-client disclosure.
        let needsDispatcher = needsRunner(caller)
        return try advertised(try metadata.filter { $0.visible(to: granted, caller: caller) }.map { try $0.advertised(to: caller) }, run: needsDispatcher,
                              keyCaller: caller.kind == .key, runOnlyWithHeld: caller.kind == .session,
                              hootLevel: caller.standsInForHoot, compact: caller.compactList, daily: caller.isFullControlKey).map { $0.advertisedValue(to: caller) }
    }
    /// Who is shown the runner. AI-app keys, Hoot, and (11 Oct) a session's own client: all three can only call
    /// listed tools, so without it the held tools are named and unreachable. A session's listing still passes
    /// through its grant, so a session whose grant has no runner is not shown one.
    public static func needsRunner(_ caller: BackendDeckCoreSecurityCaller) -> Bool {
        caller.kind == .key || caller.kind == .local || caller.kind == .session
    }
    public static func names(_ args: NativeRPCValue) -> [String] {
        if let name = args["tools"].string { return name.isEmpty ? [] : [name] }
        return (args["tools"].elements ?? []).compactMap(\.string).filter { !$0.isEmpty }
    }
    public static func requestedArea(_ args: NativeRPCValue) -> String? {
        guard let raw = args["area"].string else { return nil }
        let area = BackendDeckCoreCatalogueRules.trim(raw).lowercased()
        return area.isEmpty ? nil : area
    }
    public static func answer(_ args: NativeRPCValue, catalogue: [BackendDeckCoreCatalogueMetadata], granted: Set<String>?, caller: BackendDeckCoreSecurityCaller) throws -> BackendDeckCoreSecurityToolOutput {
        let names = names(args), area = requestedArea(args)
        if names.isEmpty, area == nil {
            let available = catalogue.compactMap { $0.asListed(keyCaller: caller.kind == .key, hootLevel: caller.standsInForHoot, compact: caller.compactList, daily: caller.isFullControlKey) }
                .filter { $0.tool.id != id && $0.visible(to: granted, caller: caller) }
            let overview = areas.map { area in
                BackendDeckCoreCatalogueRules.object([
                    ("area", .string(area.id)), ("covers", .string(area.covers)),
                    ("tools", .number(Double(available.filter { areaOf($0.tool.id) == area.id }.count)))
                ])
            }
            return .init(value: .object([.init("areas", .array(overview))]),
                         summary: .object([.init("areas", .number(Double(overview.count)))]))
        }
        guard names.count <= maxNames else { throw BackendDeckCoreSecurityRefusal(.notPermitted, "describe at most \(maxNames) tools in one call") }
        var answer = NativeRPCValue.object([]), unknown: [String] = [], described: [NativeRPCValue] = [], heldCount = 0
        if let area {
            let inside = catalogue.compactMap { $0.asListed(keyCaller: caller.kind == .key, hootLevel: caller.standsInForHoot, compact: caller.compactList, daily: caller.isFullControlKey) }.filter {
                $0.tool.id != id && areaOf($0.tool.id) == area && $0.visible(to: granted, caller: caller)
            }
            if inside.isEmpty {
                if area == "sessions", caller.kind == .session {
                    answer = BackendDeckCoreCatalogueRules.object([
                        ("area", .string(area)), ("covers", .string(covers(area))),
                        ("held", .array([])), ("alreadyListed", .array([])),
                        ("note", .string("This session has no granted session tools. Ask the owner to open this saved agent’s settings → Tools, check ‘Allow only these tools’ / ‘Allowed tools’ and ‘Tools it must not use’, and allow the needed deck-control tools (mcp__deck-control__sessions_conversations, mcp__deck-control__sessions_start_agent or mcp__deck-control__sessions_chat). Then start a new session so it receives the updated grant. These settings cannot grant tools beyond the seat’s access."))
                    ])
                } else if area == "agents", caller.kind == .key, !caller.tasks,
                   catalogue.contains(where: { $0.keyGrant == "tasks" && areaOf($0.tool.id) == "agents" && $0.asListed(keyCaller: true) != nil }) {
                    answer = BackendDeckCoreCatalogueRules.object([("area", .string(area)), ("covers", .string(covers(area))), ("held", .array([])), ("alreadyListed", .array([]))])
                } else { unknown.append("no area called \(area)") }
            }
            else {
                let held = inside.filter { $0.index != nil }
                heldCount = held.count
                answer = BackendDeckCoreCatalogueRules.object([
                    ("area", .string(area)), ("covers", .string(covers(area))),
                    ("held", .array(held.map { spec in BackendDeckCoreCatalogueRules.object([
                        ("name", .string(spec.tool.wireName)), ("tier", .string(spec.tool.tier.rawValue)), ("does", .string(spec.index ?? spec.title))
                    ]) })), ("alreadyListed", BackendDeckCoreCatalogueRules.strings(inside.filter { $0.index == nil }.map { $0.tool.wireName }))
                ])
            }
        }
        if area == "sessions", caller.kind == .session,
           let granted, !BackendMCPToolNames.permits("sessions.list", granted: granted) || !BackendMCPToolNames.permits("sessions.send", granted: granted) {
            if answer.fields?.isEmpty != false {
                unknown.removeAll { $0 == "no area called sessions" }
                answer = BackendDeckCoreCatalogueRules.object([("area", .string("sessions")), ("held", .array([])), ("alreadyListed", .array([]))])
            }
            answer = answer.setting("note", .string(BackendSessionDirectory.toolRefusal))
        }
        if area == "agents", caller.kind == .key, !caller.tasks {
            let hidden = catalogue.filter { $0.keyGrant == "tasks" && areaOf($0.tool.id) == "agents" && $0.asListed(keyCaller: true) != nil }.count
            if hidden > 0 {
                answer = answer.setting("taskToolsHidden", .number(Double(hidden))).setting("note", .string("\(hidden) task tools hidden. Turn on 'Your tasks' for key \(caller.keyName ?? caller.keyID ?? "this key") in Settings → Connect an AI app."))
            }
        }
        for name in names {
            guard let found = catalogue.first(where: { $0.tool.id == name || $0.tool.wireName == name || $0.aliases.contains(name) }),
                  let spec = found.asListed(keyCaller: caller.kind == .key, hootLevel: caller.standsInForHoot, compact: caller.compactList, daily: caller.isFullControlKey), spec.visible(to: granted, caller: caller) else {
                unknown.append("no tool called \(name)" + (caller.kind != .key ? "" : BackendDeckCoreToolNames.hint(name, among: catalogue.compactMap {
                    $0.asListed(keyCaller: true, hootLevel: caller.standsInForHoot, compact: caller.compactList, daily: caller.isFullControlKey)
                }.filter { $0.visible(to: granted, caller: caller) }.map(\.tool.wireName)))); continue
            }
            described.append(try spec.advertised(to: caller).advertisedValue(to: caller))
        }
        if !names.isEmpty { answer = answer.setting("tools", .array(described)) }
        if !unknown.isEmpty { answer = answer.setting("unknown", BackendDeckCoreCatalogueRules.strings(unknown)) }
        var summary = NativeRPCValue.object([])
        if let area { summary = summary.setting("area", .string(area)).setting("held", .number(Double(heldCount))) }
        summary = summary.setting("described", .number(Double(described.count))).setting("unknown", .number(Double(unknown.count)))
        return .init(value: answer, summary: summary)
    }
    public static func tools(catalogue: @escaping @Sendable () -> [BackendDeckCoreCatalogueMetadata]) throws -> BackendDeckCoreCatalogueBundle {
        let schema = BackendDeckCoreCatalogueRules.object([("type", .string("object")), ("properties", BackendDeckCoreCatalogueRules.object([
            ("area", BackendDeckCoreCatalogueRules.object([("type", .string("string")), ("description", .string("One area from the list below, to see the tools in it."))])),
            ("tools", BackendDeckCoreCatalogueRules.object([("type", .string("array")), ("items", .object([.init("type", .string("string"))])), ("description", .string("Tool names, to get their full arguments."))]))
        ])), ("additionalProperties", .bool(false))])
        let tool = try BackendMCPTool(id: id, wireName: wire, description: description, inputSchema: schema, tier: .read)
        let runSchema = BackendDeckCoreCatalogueRules.object([("type", .string("object")), ("properties", BackendDeckCoreCatalogueRules.object([
            ("name", BackendDeckCoreCatalogueRules.object([("type", .string("string")), ("description", .string("The tool to run, e.g. sessions_get. See tools_describe."))])),
            ("arguments", BackendDeckCoreCatalogueRules.object([("type", .string("object")), ("description", .string("That tool’s arguments, exactly as tools_describe lists them.")), ("additionalProperties", .bool(true))]))
        ])), ("required", BackendDeckCoreCatalogueRules.strings(["name"])), ("additionalProperties", .bool(false))])
        let run = try BackendMCPTool(id: runID, wireName: runWire, description: "Call one of the tools held behind tools_describe, by name. Find it by area and get its arguments there first, then pass them here as `arguments`. It runs with exactly the same permissions, confirmations and limits as calling the tool directly, and answers with that tool’s own result.", inputSchema: runSchema, tier: .read)
        let lookSchema = runSchema.removing("required").setting("properties", runSchema["properties"].setting("ticket",
            BackendDeckCoreCatalogueRules.object([("type", .string("string")), ("description", .string("Instead of name: the ticket of a call that took too long, to get its answer (once, within the hour)."))])))
        let look = try BackendMCPTool(id: lookID, wireName: lookWire, description: "Call one of the tools held behind tools_describe when you only want to look: the same as tools_run, but it refuses everything that changes something, so nothing can be changed by it. For a change use tools_run. With ticket it gives the answer of an earlier call that was still running.", inputSchema: lookSchema, tier: .read)
        return try .init(metadata: [.init(tool: tool, title: "Get a tool’s arguments"), .init(tool: run, title: "Run a tool by name"),
            .init(tool: look, title: "Look with a tool by name", audience: "keys")], policies: [
            .init(tool: tool, summary: { args, _ in
                let names = names(args), area = requestedArea(args)
                if let area, names.isEmpty { return "Describe the \(area) tools" }
                return names.isEmpty ? "Describe tools" : "Describe \(names.joined(separator: ", "))"
            }, run: { args, context in try answer(args, catalogue: catalogue(), granted: context.granted, caller: context.caller) }),
            .init(tool: run, summary: { args, _ in (try? BackendDeckCoreCatalogueRunTarget.parse(args)).map { "Run \($0.name)" } ?? "Run a tool" }, run: { _, _ in
                throw NativeRPCError(code: "internal", message: "deck-control: tools.run must be dispatched by DeckControl.call, never run directly")
            }),
            .init(tool: look, audience: "keys", summary: { args, _ in (try? BackendDeckCoreCatalogueRunTarget.parse(args)).map { "Look with \($0.name)" } ?? "Look with a tool" }, run: { _, _ in
                throw NativeRPCError(code: "internal", message: "deck-control: tools.look must be dispatched by DeckControl.call, never run directly")
            })
        ])
    }
}
