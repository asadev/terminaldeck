import Foundation

/// A profile narrows the serving catalogue before a caller token is issued.
/// CLI pre-approval alone does not establish an MCP allow-list.
public enum BackendTAGToolPolicy {
    public static func covers(_ rule: String, tool: String) -> Bool {
        if rule == tool { return true }
        guard rule.hasPrefix("mcp__"), !rule.dropFirst("mcp__".count).contains("__") else { return false }
        return tool.hasPrefix(rule + "__")
    }
    public static func intersection(_ before: [String], _ after: [String]) -> [String] {
        var result: [String] = []
        for name in before where after.contains(where: { covers($0, tool: name) }) { if !result.contains(name) { result.append(name) } }
        for name in after where before.contains(where: { covers($0, tool: name) }) { if !result.contains(name) { result.append(name) } }
        return result
    }
    public static let taskTools: Set<String> = Set(["tasks.local", "tasks.local_change", "tasks.delegate", "tasks.review", "tasks.verify", "tasks.comment", "tasks.get", "agents.settings_read", "agents.work_read", "agents.work_change", "agents.work_wait"].flatMap { [$0, $0.replacingOccurrences(of: ".", with: "_")] })
    public static func sessionNames(taskID: String?) -> Set<String> {
        taskID == nil ? BackendOrdinarySessionToolGrant.names : BackendOrdinarySessionToolGrant.names.union(taskTools)
    }
    public static func permits(server: String, id: String, wire: String, allowed: [String]?, denied: [String]) -> Bool {
        let candidates = names(server: server, id: id, wire: wire)
        if denies(denied, candidates) { return false }
        // A tool that does the work of others is refused with any of them, also by its own name in an allow-list: deny wins.
        if server == "deck-control", !denied.isEmpty,
           let older = BackendHOSTNewerSessionTools.needs.first(where: { $0.key == id || underscored($0.key) == wire })?.value,
           older.contains(where: { denies(denied, names(server: server, id: $0, wire: underscored($0))) }) { return false }
        return allowed.map { rules in rules.contains { rule in candidates.contains { covers(rule, tool: $0) } } } ?? true
    }
    private static func underscored(_ name: String) -> String { name.replacingOccurrences(of: ".", with: "_") }
    private static func names(server: String, id: String, wire: String) -> Set<String> { [id, wire, "mcp__" + server, "mcp__" + server + "__" + wire] }
    /// A tool has one name with a dot and one with an underscore: a denial written with either refuses both.
    private static func denies(_ rules: [String], _ candidates: Set<String>) -> Bool {
        rules.contains { rule in let other = underscored(rule); return candidates.contains { covers(rule, tool: $0) || covers(other, tool: $0) } }
    }
    public static func filter(_ names: Set<String>, server: String, allowed: [String]?, denied: [String]) -> Set<String> {
        Set(names.filter { name in permits(server: server, id: name, wire: name.replacingOccurrences(of: ".", with: "_"), allowed: allowed, denied: denied) })
    }
}
