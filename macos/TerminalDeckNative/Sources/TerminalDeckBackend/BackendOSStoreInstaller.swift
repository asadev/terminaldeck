import Foundation
import CryptoKit
import Darwin
import TerminalDeckNativeCore

/// store-install.ts. Shared grammar, signed index/cache, MCP input composer and
/// routines parser are reused from their owning workers. Construction has no
/// network or disk effects. Writes require exclusive native ownership.
public actor BackendOSStoreInstaller: BackendCommunityStoreProviding {
    public struct Artifact: Sendable {
        public let ok: Bool; public let bytes: Data; public let message: String
        public init(ok: Bool, bytes: Data = Data(), message: String = "") { self.ok = ok; self.bytes = bytes; self.message = message }
    }
    public typealias FetchArtifact = @Sendable (String, Int) async -> Artifact
    public typealias RunAgent = @Sendable (String, [String]) async -> NativeRPCValue
    public typealias Index = @Sendable () async -> NativeRPCValue
    public struct ClaudeOperations: Sendable {
        public let add: @Sendable (NativeRPCValue) async -> NativeRPCValue
        public let remove: @Sendable (NativeRPCValue) async -> NativeRPCValue
        public init(add: @escaping @Sendable (NativeRPCValue) async -> NativeRPCValue,
                    remove: @escaping @Sendable (NativeRPCValue) async -> NativeRPCValue) { self.add = add; self.remove = remove }
    }
    private let userData: URL, environment: [String: String], home: String, writable: Bool
    private let loadIndex: Index, fetch: FetchArtifact, runAgent: RunAgent
    private let claudeAdd: @Sendable (NativeRPCValue) async -> NativeRPCValue
    private let claudeRemove: @Sendable (NativeRPCValue) async -> NativeRPCValue
    private let environmentNames: @Sendable () async throws -> Set<String>
    private let now: @Sendable () -> Date
    private var mutating = false
    private var integrityCache: [String: (stamp: [String], digest: String)] = [:]
    private(set) var integrityHashCount = 0
    private struct Write: Sendable {
        let kind: String, path: String; let agent: String?
        init(_ kind: String, _ path: String, agent: String? = nil) { self.kind = kind; self.path = path; self.agent = agent }
        var wire: NativeRPCValue { .object([.init("kind", .string(kind)), .init("path", .string(path)), .init("agent", agent.map(NativeRPCValue.string) ?? .missing)]) }
        init?(_ raw: NativeRPCValue) { guard let kind = raw["kind"].string, let path = raw["path"].string else { return nil }; self.kind = kind; self.path = path; agent = raw["agent"].string }
    }
    private struct KindResult { let ok: Bool, message: String; let writes: [Write] }
    private struct TreeWriteFailure: Error, LocalizedError {
        let writes: [Write]; let cause: Error
        var errorDescription: String? { cause.localizedDescription }
    }
    public init(userData: URL, environment: [String: String], home: String, writable: Bool = false,
                loadIndex: @escaping Index, fetchArtifact: @escaping FetchArtifact = BackendOSStoreInstaller.fetchArtifact,
                runAgent: @escaping RunAgent = { _, _ in .object([.init("ok", .bool(false)), .init("message", .string("The native agent command runner is unavailable."))]) },
                claudeMCP: BackendMcpClientWriter? = nil, claudeOperations: ClaudeOperations? = nil,
                environmentNames: @escaping @Sendable () async throws -> Set<String> = { [] },
                now: @escaping @Sendable () -> Date = Date.init) throws {
        guard userData.isFileURL, userData.path.hasPrefix("/"), home.hasPrefix("/") else { throw NativeRPCError.invalidArguments("Community installation needs the app's own data root and absolute user home.") }
        self.userData = userData.standardizedFileURL; self.environment = environment; self.home = home; self.writable = writable
        self.loadIndex = loadIndex; fetch = fetchArtifact; self.runAgent = runAgent; self.environmentNames = environmentNames; self.now = now
        claudeAdd = { request in if let claudeOperations { return await claudeOperations.add(request) }; guard let claudeMCP else { return Self.result(false, "The native Claude MCP configuration writer is unavailable.") }; return await claudeMCP.add(request) }
        claudeRemove = { request in if let claudeOperations { return await claudeOperations.remove(request) }; guard let claudeMCP else { return Self.result(false, "The native Claude MCP configuration writer is unavailable.") }; return await claudeMCP.remove(request) }
    }
    public static func agentHome(_ agent: String, environment: [String: String], home: String) -> String {
        let key = agent == "claude" ? "CLAUDE_CONFIG_DIR" : agent == "codex" ? "CODEX_HOME" : "GEMINI_CLI_HOME"
        let configured = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if agent == "gemini" { return URL(fileURLWithPath: configured.flatMap { $0.isEmpty ? nil : $0 } ?? home).appendingPathComponent(".gemini").path }
        return configured.flatMap { $0.isEmpty ? nil : $0 } ?? URL(fileURLWithPath: home).appendingPathComponent(agent == "claude" ? ".claude" : ".codex").path
    }
    public static func agentHomes(environment: [String: String], home: String) -> NativeRPCValue { .object(BackendSharedStoreManifest.agents.map { .init($0, .string(agentHome($0, environment: environment, home: home))) }) }
    public static func itemsDirectory(_ userData: URL) -> URL { userData.appendingPathComponent("community/items") }
    public static func ledgerFile(_ userData: URL) -> URL { userData.appendingPathComponent("community/installed.json") }
    public static func backupsDirectory(_ userData: URL) -> URL { userData.appendingPathComponent("community/backups") }
    public static func folderName(publisher: String, item: String) -> String { publisher + "." + item }
    public static func plannedTargets(row: NativeRPCValue, agents: [String], homes: NativeRPCValue, userData: String) -> [String] {
        BackendCommunityProjection.plannedTargets(row: row, agents: agents, homes: homes, userData: userData)
    }
    private static let installable = ["skill", "instructions", "mcp", "routine"]
    public static let unsupported: [String: String] = [
        "hooks": "Hook sets are not installed from the store in this version. The Hooks screen writes them.",
        "extension": "Chrome extensions are retired in the native Mac app, so this item cannot be installed.",
        "tool": "This is a listing, not a download. Open it with the link on the row."]
    private static func result(_ ok: Bool, _ message: String) -> NativeRPCValue { .object([.init("ok", .bool(ok)), .init("message", .string(message))]) }
    public static func readLedger(_ userData: URL) -> [NativeRPCValue] {
        guard let data = try? Data(contentsOf: ledgerFile(userData)), let parsed = try? NativeRPCValue.parseJSON(data), parsed.fields != nil,
              let entries = parsed["items"].elements else { return [] }
        return entries.filter { $0["id"].string != nil && $0["root"].string != nil && $0["writes"].elements != nil }
    }
    public func installed() -> [NativeRPCValue] { Self.readLedger(userData) }
    private func writeLedger(_ records: [NativeRPCValue]) throws { try Self.writeAtomic(.object([.init("v", .number(1)), .init("items", .array(records))]), file: Self.ledgerFile(userData)) }
    public static func treeDigest(_ files: [BackendOSStoreArchive.File]) -> String {
        var hash = SHA256()
        for file in files.sorted(by: { $0.path.utf16.lexicographicallyPrecedes($1.path.utf16) }) {
            hash.update(data: Data(file.path.utf8)); hash.update(data: Data([0])); hash.update(data: Data(SHA256.hash(data: file.bytes))); hash.update(data: Data([10]))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private static func readTree(_ root: URL, prefix: String = "") -> [BackendOSStoreArchive.File] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        var result: [BackendOSStoreArchive.File] = []
        for name in names.sorted() {
            let url = root.appendingPathComponent(name), path = prefix.isEmpty ? name : prefix + "/" + name
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]), values.isSymbolicLink != true else { continue }
            if values.isDirectory == true { result += readTree(url, prefix: path) }
            else if values.isRegularFile == true, let bytes = try? Data(contentsOf: url) { result.append(.init(path: path, bytes: bytes)) }
        }
        return result
    }
    /// Metadata notices edits in nested folders without rereading and hashing every payload on each refresh.
    private func installedDigest(_ root: URL) -> String {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        var stamp: [String] = []
        func visit(_ url: URL) {
            guard let values = try? url.resourceValues(forKeys: keys) else { stamp.append(url.path + ":missing"); return }
            stamp.append("\(url.path):\(values.fileSize ?? -1):\(values.contentModificationDate?.timeIntervalSince1970 ?? -1):\(values.creationDate?.timeIntervalSince1970 ?? -1):\(values.isSymbolicLink == true)")
            if values.isDirectory == true && values.isSymbolicLink != true {
                for name in ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted() { visit(url.appendingPathComponent(name)) }
            }
        }
        visit(root)
        if let cached = integrityCache[root.path], cached.stamp == stamp { return cached.digest }
        let digest = Self.treeDigest(Self.readTree(root)); integrityHashCount += 1
        integrityCache[root.path] = (stamp, digest)
        return digest
    }
    private func homes() -> NativeRPCValue { Self.agentHomes(environment: environment, home: home) }
    /// The screen's plan is the installer's source of filesystem destinations.
    /// One-agent plans identify that agent's payload and optional memory file;
    /// index zero is always the retained item root, including for MCP items.
    private func plannedDestination(row: NativeRPCValue, agents: [String], at index: Int) throws -> URL {
        let plan = Self.plannedTargets(row: row, agents: agents, homes: homes(), userData: userData.path)
        guard plan.indices.contains(index), plan[index].hasPrefix("/"), !plan[index].contains("\0") else {
            throw NativeRPCError(code: "unavailable", message: "The shared community plan has no usable filesystem destination for this item.")
        }
        return URL(fileURLWithPath: plan[index])
    }
    private func baseView(_ loaded: NativeRPCValue, items: [NativeRPCValue]) -> NativeRPCValue {
        var view = loaded.removing("index").setting("items", .array(items)).setting("homes", homes()).setting("folder", .string(Self.itemsDirectory(userData).path))
        if loaded["ok"].bool == true { view = view.setting("why", .null) }
        else { for key in ["from", "at", "stale", "because"] { view = view.setting(key, .null) } }
        return view
    }
    public func view() async throws -> NativeRPCValue {
        let records = installed(), loaded = await loadIndex()
        let roots = Set(records.compactMap { $0["root"].string })
        integrityCache = integrityCache.filter { roots.contains($0.key) }
        guard loaded["ok"].bool == true else { return baseView(loaded, items: []) }
        let index = loaded["index"], rows = index["items"].elements ?? []
        var items = rows.map { row in stateOf(row, record: records.first { $0["id"] == row["id"] }, index: index) }
        for record in records where !rows.contains(where: { $0["id"] == record["id"] }) {
            items.append(Self.itemView(row: Self.rowFromRecord(record), state: "withdrawn", note: "This is no longer listed in the store. It is still installed here.", record: record))
        }
        return baseView(loaded, items: items)
    }
    private static func itemView(row: NativeRPCValue, state: String, note: String?, record: NativeRPCValue?) -> NativeRPCValue {
        .object([.init("row", row), .init("state", .string(state)), .init("note", note.map(NativeRPCValue.string) ?? .null), .init("installed", record ?? .null)])
    }
    private func stateOf(_ row: NativeRPCValue, record: NativeRPCValue?, index: NativeRPCValue) -> NativeRPCValue {
        let withdrawn = BackendAppStoreIndex.revocation(index, id: row["id"].string ?? "", version: record?["version"].string ?? row["version"].string ?? "")
        let state: String, note: String?
        if let record {
            if installedDigest(URL(fileURLWithPath: record["root"].string ?? "")) != record["tree"].string {
                state = "damaged"; note = "The copy on this machine no longer matches what was installed. Remove it and install it again."
            } else if let withdrawn { state = "withdrawn"; note = "Withdrawn after you installed it: \(withdrawn["reason"].string ?? "")" }
            else if record["version"] != row["version"] { state = "outdated"; note = "Version \(row["version"].string ?? "") is available." }
            else { state = "installed"; note = nil }
        } else if let withdrawn { state = "withdrawn"; note = "Withdrawn: \(withdrawn["reason"].string ?? "")" }
        else if !Self.installable.contains(row["kind"].string ?? "") { state = "unsupported"; note = Self.unsupported[row["kind"].string ?? ""] }
        else if !(row["platforms"].elements ?? []).contains(.string("darwin")) { state = "unsupported"; note = "This item does not run on this kind of computer." }
        else { state = "available"; note = nil }
        return Self.itemView(row: row, state: state, note: note, record: record)
    }
    public func install(id: String, choice raw: NativeRPCValue = .object([])) async throws -> NativeRPCValue {
        try await installGuarded(id: id, choice: raw, beforeWrite: {})
    }
    public func installGuarded(id: String, choice raw: NativeRPCValue = .object([]), beforeWrite: @escaping @Sendable () async throws -> Void) async throws -> NativeRPCValue {
        guard writable else { throw NativeRPCError(code: "unavailable", message: "The community installer cannot write while Node owns the app's data.") }
        guard !mutating else { throw NativeRPCError(code: "unavailable", message: "Another community installation is changing files. Try again when it finishes.") }; mutating = true; defer { mutating = false }
        let choice = BackendCommunityChannels.readChoice(raw), records = installed()
        let scopedFolder = choice["folder"].string.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path }
        let destinationKey = scopedFolder.map { String(SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined().prefix(20)) }
        let loaded = await loadIndex()
        guard loaded["ok"].bool == true else { return Self.result(false, loaded["why"].string ?? "The community store could not be read.") }
        guard let row = loaded["index"]["items"].elements?.first(where: { $0["id"].string == id }) else { return Self.result(false, "This store has no item with that name.") }
        if let withdrawn = BackendAppStoreIndex.revocation(loaded["index"], id: id, version: row["version"].string ?? "") { return Self.result(false, "This has been withdrawn: \(withdrawn["reason"].string ?? "")") }
        let kind = row["kind"].string ?? ""
        let installationID = kind == "skill" && destinationKey != nil ? id + "@" + destinationKey! : id
        // 25 Dec: an older installation (the row says "Update") is replaced by this one; the same version is refused as before.
        let old = records.first { ($0["installationID"].string ?? $0["id"].string) == installationID }
        if let old, old["version"] == row["version"] { return Self.result(false, "This is already installed in that location.") }
        let others = records.filter { ($0["installationID"].string ?? $0["id"].string) != installationID }
        guard Self.installable.contains(kind) else { return Self.result(false, Self.unsupported[kind] ?? "This app does not install that kind of item.") }
        guard (row["platforms"].elements ?? []).contains(.string("darwin")) else { return Self.result(false, "This item does not run on this kind of computer.") }
        let artifact = row["artifact"]
        guard row["delivery"].string == "repo", !artifact.isNullish, !row["install"].isNullish else { return Self.result(false, "This item is a listing rather than a download, so there is nothing to install.") }
        let known = BackendSharedStoreManifest.agents.filter { (row["agents"].elements ?? []).contains(.string($0)) }
        if kind != "routine" && known.isEmpty { return Self.result(false, "This item names no coding tool this app can write to.") }
        let asked = (choice["agents"].elements ?? old?["agents"].elements)?.compactMap(\.string) ?? known, agents = kind == "routine" ? [] : known.filter(asked.contains)
        if kind != "routine" && agents.isEmpty { return Self.result(false, "Choose at least one tool to install this into.") }
        let downloaded = await fetch(artifact["url"].string ?? "", BackendOSStoreArchive.Limits.small.archiveBytes)
        if !downloaded.ok { return Self.result(false, downloaded.message) }
        guard artifact["bytes"].number == Double(downloaded.bytes.count), BackendAppStoreIndex.artifactMatches(downloaded.bytes, expectedHex: artifact["sha256"].string ?? "") else { return Self.result(false, BackendAppStoreIndex.digestRefusal) }
        let opened = BackendOSStoreArchive.read(downloaded.bytes)
        guard let unpacked = opened.files else { return Self.result(false, opened.why ?? "This item’s archive is empty.") }
        let files = BackendOSStoreArchive.stripSingleRoot(unpacked)
        guard !files.isEmpty else { return Self.result(false, "This item’s archive is empty.") }
        guard let manifestFile = BackendOSStoreArchive.fileAt(files, path: BackendSharedStoreManifest.manifestFile) else { return Self.result(false, "This item ships no \(BackendSharedStoreManifest.manifestFile), so there is nothing to check it against.") }
        let publisher = row["publisher"].string ?? "", item = id.components(separatedBy: "/").dropFirst().first ?? id
        let parsed = BackendSharedStoreManifest.parse(String(decoding: manifestFile.bytes, as: UTF8.self), expectedPublisher: publisher, expectedID: item)
        guard let manifest = parsed.value else { return Self.result(false, parsed.why ?? "This manifest could not be read.") }
        if let disagreement = Self.disagrees(row: row, manifest: manifest) { return Self.result(false, disagreement) }
        let tier = BackendSharedStoreManifest.deriveTier(kind: kind, files: files.map { .init(path: $0.path, bytes: $0.bytes.count, mode: $0.mode) })
        if Double(tier.tier) > (row["tier"].number ?? 0) { return Self.result(false, "The store says this reaches less of your machine than it does: the list says \(Int(row["tier"].number ?? 0)), and what arrived is \(tier.tier), because \(tier.because). Nothing was installed.") }
        let folder = Self.folderName(publisher: publisher, item: item)
        if kind == "skill" {
            let targets = choice["folder"].string == nil ? agents : SkillCommandNames.ais
            do {
                try SkillCommandNames.require(folder, targets: targets)
                let selected = BackendOSStoreArchive.filesUnder(files, directory: manifest["install"]["dir"].string ?? ".")
                for file in selected { try SkillCommandNames.requireFile(path: file.path, text: String(decoding: file.bytes, as: UTF8.self), targets: targets) }
            } catch { return Self.result(false, error.localizedDescription) }
        }
        let retainedRoot = try plannedDestination(row: row, agents: agents, at: 0)
        let root = kind == "skill" && destinationKey != nil ? URL(fileURLWithPath: retainedRoot.path + "." + destinationKey!) : retainedRoot
        var writes: [Write] = [], kept: Kept?
        if old != nil, kind == "mcp" { // a missing answer is said while the old version still runs
            do { _ = try await mcpBuild(manifest: manifest, choice: choice) } catch { return Self.result(false, error.localizedDescription) }
        }
        do {
            try await beforeWrite()
            if let old {
                kept = Self.keep(old, marker: folder)
                if let problem = try await undoInstallation(old, records: records, beforeWrite: beforeWrite) { return Self.result(false, problem + putBack(kept, others: others, marker: folder)) }
            }
            if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
            writes = try Self.writeTree(root, files: files)
            let applied = await installKind(row: row, manifest: manifest, item: item, folder: folder, files: files, agents: agents, choice: choice, beforeWrite: beforeWrite)
            if !applied.ok { await rollback(applied.writes, marker: folder); try? FileManager.default.removeItem(at: root); return Self.result(false, applied.message + putBack(kept, others: others, marker: folder)) }
            writes += applied.writes
            let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var record = NativeRPCValue.object([])
            for key in ["id", "publisher", "kind", "name", "summary", "version", "licence", "category"] { record = record.setting(key, row[key]) }
            record = record.setting("item", .string(item)).setting("repo", row["source"]["repo"]).setting("commit", row["source"]["commit"]).setting("sha256", artifact["sha256"])
                .setting("tier", .number(Double(tier.tier))).setting("agents", .array(agents.map(NativeRPCValue.string))).setting("installedAt", .string(formatter.string(from: now())))
                .setting("root", .string(root.path)).setting("tree", .string(Self.treeDigest(files))).setting("writes", .array(writes.map(\.wire)))
            record = record.setting("installationID", .string(installationID))
            if kind == "skill", let scopedFolder { record = record.setting("projectFolder", .string(scopedFolder)) }
            try writeLedger(others + [record]); return Self.result(true, applied.message)
        } catch { await rollback(writes, marker: folder); try? FileManager.default.removeItem(at: root); return Self.result(false, error.localizedDescription + putBack(kept, others: others, marker: folder)) }
    }
    /// What an update takes away, kept in memory until the new version stands.
    private struct Kept { let record: NativeRPCValue; var files: [(path: String, bytes: Data, mode: Int)] = [], blocks: [(path: String, body: String)] = [] }
    private static func keep(_ record: NativeRPCValue, marker: String) -> Kept {
        var kept = Kept(record: record)
        for write in (record["writes"].elements ?? []).compactMap(Write.init) {
            if write.kind == "file", let bytes = try? Data(contentsOf: URL(fileURLWithPath: write.path)) {
                let mode = (try? FileManager.default.attributesOfItem(atPath: write.path))?[.posixPermissions] as? Int
                kept.files.append((write.path, bytes, mode ?? 0o644))
            } else if write.kind == "block", let text = try? String(contentsOfFile: write.path, encoding: .utf8) {
                let markers = blockMarkers(marker)
                if let start = text.range(of: markers.start + "\n"), let end = text.range(of: "\n" + markers.end, range: start.upperBound..<text.endIndex) {
                    kept.blocks.append((write.path, String(text[start.upperBound..<end.lowerBound])))
                }
            }
        }
        return kept
    }
    /// A failed update puts the old version's files back and says where that leaves the person.
    private func putBack(_ kept: Kept?, others: [NativeRPCValue], marker: String) -> String {
        guard let kept else { return "" }
        // The AI's own command removed the server; its private answers are not kept, so it cannot be added again here.
        // A server that could not be removed is still on the ledger, and its files come back with it.
        func key(_ row: NativeRPCValue) -> String? { row["installationID"].string ?? row["id"].string }
        let was = kept.record["writes"].elements ?? [], remaining = installed().first { key($0) == key(kept.record) }?["writes"].elements ?? []
        let writes = was.filter { $0["kind"].string != "server" || remaining.contains($0) }
        guard !was.contains(where: { $0["kind"].string == "server" }) || writes.contains(where: { $0["kind"].string == "server" }) else {
            return " The old version was removed. Install it again."
        }
        do {
            for file in kept.files {
                let target = URL(fileURLWithPath: file.path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try file.bytes.write(to: target, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: file.mode], ofItemAtPath: file.path)
            }
            for block in kept.blocks { try Self.writeBlock(file: URL(fileURLWithPath: block.path), marker: marker, body: block.body, backups: nil) }
            try writeLedger(others + [kept.record.setting("writes", .array(writes))]); return " The old version is still installed."
        } catch { return " The old version could not be put back. Install it again." }
    }
    private func mcpBuild(manifest: NativeRPCValue, choice: NativeRPCValue) async throws -> BackendMcpClientStoreRules.Install {
        let entry: NativeRPCValue = .object([.init("name", manifest["name"]), .init("command", .string(BackendSharedStoreManifest.composeMcpCommand(manifest["install"]))), .init("inputs", manifest["install"]["inputs"])])
        return try BackendMcpClientStoreRules.buildInstall(entry, values: choice["values"], available: try await environmentNames())
    }
    private func installKind(row: NativeRPCValue, manifest: NativeRPCValue, item: String, folder: String, files: [BackendOSStoreArchive.File], agents: [String], choice: NativeRPCValue,
                             beforeWrite: @escaping @Sendable () async throws -> Void) async -> KindResult {
        let install = manifest["install"], kind = install["kind"].string ?? ""; var writes: [Write] = []
        func failed(_ message: String) -> KindResult { .init(ok: false, message: message, writes: writes) }
        do {
            if kind == "skill" {
                let dir = install["dir"].string ?? ".", selected = BackendOSStoreArchive.filesUnder(files, directory: dir)
                guard BackendOSStoreArchive.fileAt(selected, path: "SKILL.md") != nil else { return failed("This skill has no SKILL.md\(dir == "." ? "" : " in " + dir).") }
                if let projectFolder = choice["folder"].string, !projectFolder.isEmpty {
                    guard projectFolder.hasPrefix("/"), !projectFolder.contains("\0") else { return failed("Choose an absolute project folder.") }
                    let base = URL(fileURLWithPath: projectFolder).resolvingSymlinksInPath().standardizedFileURL
                    if let granted = choice["projectRoot"].string {
                        let boundary = URL(fileURLWithPath: granted).resolvingSymlinksInPath().standardizedFileURL.path
                        guard base.path == boundary || base.path.hasPrefix(boundary + "/") else { return failed("The project's folder moved outside this session's grant.") }
                    }
                    let claude = base.appendingPathComponent(".claude"), skills = claude.appendingPathComponent("skills")
                    for component in [claude, skills] {
                        if FileManager.default.fileExists(atPath: component.path), (try component.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == true { return failed("The project's skills folder must stay inside its project.") }
                    }
                    let target = skills.appendingPathComponent(folder)
                    guard target.resolvingSymlinksInPath().path.hasPrefix(base.path + "/") else { return failed("The skills folder points outside the selected project.") }
                    guard !FileManager.default.fileExists(atPath: target.path) else { return failed("A skill with that folder name is already installed in the project.") }
                    try await beforeWrite()
                    for component in [claude, skills] {
                        if FileManager.default.fileExists(atPath: component.path), (try component.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink == true { return failed("The project's skills folder must stay inside its project.") }
                    }
                    guard target.resolvingSymlinksInPath().path.hasPrefix(base.path + "/") else { return failed("The skills folder moved outside the selected project.") }
                    writes += try Self.writeTree(target, files: selected)
                    return .init(ok: true, message: "Installed \(manifest["name"].string ?? "") in the selected project.", writes: writes)
                }
                for agent in agents {
                    let target = try plannedDestination(row: row, agents: [agent], at: 1)
                    if FileManager.default.fileExists(atPath: target.path) { return failed("There is already a folder at \(target.path), so nothing was written.") }
                    writes += try Self.writeTree(target, files: selected)
                    if agent == "codex" {
                        let memory = try plannedDestination(row: row, agents: [agent], at: 2)
                        try Self.writeBlock(file: memory, marker: folder, body: "Skill available: \(manifest["name"].string ?? "") — \(target.path)/SKILL.md", backups: Self.backupsDirectory(userData))
                        writes.append(Write("block", memory.path, agent: agent))
                    }
                }
            } else if kind == "instructions" {
                let sourcePath = install["file"].string ?? ""
                guard let source = BackendOSStoreArchive.fileAt(files, path: sourcePath) else { return failed("This item has no \(sourcePath) in it.") }
                for agent in agents {
                    let target = try plannedDestination(row: row, agents: [agent], at: 1)
                    try Self.writeAtomic(Data(String(decoding: source.bytes, as: UTF8.self).utf8), file: target); writes.append(Write("file", target.path))
                    let memory = try plannedDestination(row: row, agents: [agent], at: 2), body = agent == "codex" ? "Standing instructions: \(manifest["name"].string ?? "") — \(target.path)" : "@instructions/\(folder).md"
                    try Self.writeBlock(file: memory, marker: folder, body: body, backups: Self.backupsDirectory(userData)); writes.append(Write("block", memory.path, agent: agent))
                }
            } else if kind == "routine" {
                let sourcePath = install["file"].string ?? ""
                guard let source = BackendOSStoreArchive.fileAt(files, path: sourcePath) else { return failed("This item has no \(sourcePath) in it.") }
                let selectedFolder = choice["folder"].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !selectedFolder.isEmpty else { return failed("Choose the folder this routine will run in before installing it.") }
                let id = (row["publisher"].string ?? "") + "-" + item
                let parsed = BackendRoutinesFormat.parseRoutine(id, text: Self.setRoutineFolder(String(decoding: source.bytes, as: UTF8.self), folder: selectedFolder))
                guard var routine = parsed.routine else { return failed(parsed.problems.joined(separator: " ")) }; routine.enabled = false
                let target = try plannedDestination(row: row, agents: [], at: 1)
                guard !FileManager.default.fileExists(atPath: target.path) else { return failed("There is already a routine called \(id), so nothing was written.") }
                try Self.writeAtomic(Data(BackendRoutinesFormat.serializeRoutine(routine).utf8), file: target); writes.append(Write("file", target.path))
                return .init(ok: true, message: "Installed \(manifest["name"].string ?? ""), switched off.", writes: writes)
            } else if kind == "mcp" {
                let name = Self.mcpName(row)
                let built = try await mcpBuild(manifest: manifest, choice: choice), argv = try BackendMcpClientCommands.tokenize(built.command)
                for agent in agents {
                    let added: NativeRPCValue
                    if agent == "claude" { added = await claudeAdd(.object([.init("name", .string(name)), .init("scope", .string("user")), .init("transport", .string("stdio")), .init("command", .string(built.command)), .init("url", .string("")), .init("extras", .array(built.extras.map(NativeRPCValue.string))), .init("projectPath", .null)])) }
                    else { added = await runAgent(agent, Self.mcpAddArguments(agent: agent, name: name, argv: argv, extras: built.extras)) }
                    guard added["ok"].bool == true else { return failed(added["message"].string ?? "The native MCP writer did not answer.") }
                    writes.append(Write("server", name, agent: agent))
                }
                return .init(ok: true, message: "Added \(name).", writes: writes)
            } else { return failed(Self.unsupported[kind] ?? "This app does not install that kind of item.") }
            return .init(ok: true, message: "Installed \(manifest["name"].string ?? "").", writes: writes)
        } catch {
            if let tree = error as? TreeWriteFailure { writes += tree.writes }
            return failed(error.localizedDescription)
        }
    }
    public func remove(id: String) async throws -> NativeRPCValue {
        try await removeGuarded(id: id, beforeWrite: {})
    }
    public func removeGuarded(id: String, beforeWrite: @escaping @Sendable () async throws -> Void) async throws -> NativeRPCValue {
        guard writable else { throw NativeRPCError(code: "unavailable", message: "The community installer cannot write while Node owns the app's data.") }
        guard !mutating else { throw NativeRPCError(code: "unavailable", message: "Another community installation is changing files. Try again when it finishes.") }; mutating = true; defer { mutating = false }
        let records = installed()
        let matches = records.filter { ($0["installationID"].string ?? $0["id"].string) == id || $0["id"].string == id }
        guard matches.count == 1, let record = matches.first else { return Self.result(false, matches.isEmpty ? "That is not installed." : "This skill is installed in more than one location. Remove the selected location from Skills.") }
        if let problem = try await undoInstallation(record, records: records, beforeWrite: beforeWrite) { return Self.result(false, problem) }
        return Self.result(true, "Removed \(record["name"].string ?? "").")
    }
    /// Undoes one ledger entry and takes it off the ledger. What could not be undone stays recorded and is answered.
    private func undoInstallation(_ record: NativeRPCValue, records: [NativeRPCValue], beforeWrite: @escaping @Sendable () async throws -> Void) async throws -> String? {
        let recordKey = record["installationID"].string ?? record["id"].string
        func isSelected(_ row: NativeRPCValue) -> Bool { (row["installationID"].string ?? row["id"].string) == recordKey }
        var left: [NativeRPCValue] = [], problems: [String] = []
        for raw in (record["writes"].elements ?? []).reversed() {
            guard let write = Write(raw) else { left.insert(raw, at: 0); problems.append("An installed write record could not be read."); continue }
            try await beforeWrite()
            if let problem = await undoOne(write, record: record) { left.insert(raw, at: 0); problems.append(problem) }
        }
        if !left.isEmpty { try writeLedger(records.map { isSelected($0) ? $0.setting("writes", .array(left)) : $0 }); return "Some of it could not be removed: " + problems.joined(separator: " ") }
        try writeLedger(records.filter { !isSelected($0) }); return nil
    }
    /// Retarget only the selected skill's ledger entries, so later removal uses its new folder.
    public func renameSkillGuarded(folder: String, name: String, beforeWrite: @escaping @Sendable () async throws -> Void) async throws {
        guard writable, !mutating else { throw NativeRPCError(code: "busy", message: "Another Store change is saving. Try again when it finishes.") }
        mutating = true; defer { mutating = false }
        let records = installed()
        let matches = records.indices.filter { index in
            records[index]["kind"].string == "skill" && (records[index]["writes"].elements ?? []).contains { $0["kind"].string == "dir" && $0["path"].string == folder }
        }
        guard matches.count == 1, let index = matches.first else { throw NativeRPCError(code: "rename-refused", message: "The Store cannot identify this skill installation. Nothing was renamed.") }
        let record = records[index], root = record["root"].string ?? ""
        let writes = record["writes"].elements ?? []
        guard writes.allSatisfy({ raw in
            guard let write = Write(raw), write.kind == "file" || write.kind == "dir" else { return false }
            return write.path == folder || write.path.hasPrefix(folder + "/") || write.path == root || write.path.hasPrefix(root + "/")
        }) else { throw NativeRPCError(code: "rename-refused", message: "This older Store installation also owns other files. Those linked files need to be renamed together. Nothing was renamed.") }
        let source = URL(fileURLWithPath: folder), original = try Data(contentsOf: source.appendingPathComponent("SKILL.md"))
        try await beforeWrite()
        let target = try BackendSkillRenameFiles.move(folder: source, name: name)
        do {
            var next = records
            next[index] = record.setting("writes", .array(writes.map { raw in
                guard let path = raw["path"].string, path == folder || path.hasPrefix(folder + "/") else { return raw }
                return raw.setting("path", .string(target.path + String(path.dropFirst(folder.count))))
            })).setting("skillName", .string(name))
            try writeLedger(next)
        } catch {
            try? original.write(to: target.appendingPathComponent("SKILL.md"), options: .atomic)
            try? FileManager.default.moveItem(at: target, to: source)
            throw error
        }
    }
    private func undoOne(_ write: Write, record: NativeRPCValue) async -> String? {
        do {
            let marker = Self.folderName(publisher: record["publisher"].string ?? "", item: record["item"].string ?? "")
            if write.kind == "server" {
                let agent = write.agent ?? "claude", gone = agent == "claude" ? await claudeRemove(.object([.init("name", .string(write.path)), .init("scope", .string("user")), .init("projectPath", .null)])) : await runAgent(agent, Self.mcpRemoveArguments(agent: agent, name: write.path))
                return gone["ok"].bool == true ? nil : "\(CodingAICatalog.label(agent)) could not remove \(write.path): \(gone["message"].string ?? "The native writer did not answer.")"
            }
            if write.kind == "block" { _ = try Self.removeBlock(file: URL(fileURLWithPath: write.path), marker: marker); return nil }
            if write.kind == "file" {
                if FileManager.default.fileExists(atPath: write.path) {
                    let properties = try URL(fileURLWithPath: write.path).resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard properties.isDirectory != true || properties.isSymbolicLink == true else { throw NativeRPCError(code: "remove-refused", message: "A directory now occupies this file's path, so it was left alone.") }
                    try FileManager.default.removeItem(atPath: write.path)
                }
                return nil
            }
            Self.pruneEmpty(URL(fileURLWithPath: write.path)); return nil
        } catch { return "\(write.path): \(error.localizedDescription)" }
    }
    private func rollback(_ writes: [Write], marker: String) async {
        for write in writes.reversed() {
            if write.kind == "server" { let agent = write.agent ?? "claude"; if agent == "claude" { _ = await claudeRemove(.object([.init("name", .string(write.path)), .init("scope", .string("user")), .init("projectPath", .null)])) } else { _ = await runAgent(agent, Self.mcpRemoveArguments(agent: agent, name: write.path)) } }
            else if write.kind == "block" { _ = try? Self.removeBlock(file: URL(fileURLWithPath: write.path), marker: marker) }
            else { try? FileManager.default.removeItem(atPath: write.path) }
        }
    }
    public static func mcpName(_ row: NativeRPCValue) -> String { (row["publisher"].string ?? "") + "-" + (row["id"].string?.components(separatedBy: "/").dropFirst().first ?? row["id"].string ?? "") }
    public static func mcpAddArguments(agent: String, name: String, argv: [String], extras: [String]) -> [String] {
        agent == "codex" ? ["mcp", "add", name] + extras.flatMap { ["--env", $0] } + ["--"] + argv : ["mcp", "add", "-s", "user", "-t", "stdio"] + extras.flatMap { ["-e", $0] } + [name] + argv
    }
    public static func mcpRemoveArguments(agent: String, name: String) -> [String] { agent == "codex" ? ["mcp", "remove", name] : ["mcp", "remove", "-s", "user", name] }
    public static func setRoutineFolder(_ text: String, folder: String) -> String {
        let document = BackendRoutinesFormat.splitDocument(text), kept = document.header.filter { $0.range(of: #"^\s*in\s*:"#, options: [.regularExpression, .caseInsensitive]) == nil }
        return (document.heading.map { "# \($0)\n\n" } ?? "") + (kept + ["in: " + folder]).joined(separator: "\n") + "\n\n---\n\n" + (document.prompt ?? "") + "\n"
    }
    public static func sameInstall(_ a: NativeRPCValue, _ b: NativeRPCValue) -> Bool { stable(a) == stable(b) }
    private static func stable(_ value: NativeRPCValue) -> String {
        if let array = value.elements { return "[" + array.map(stable).joined(separator: ",") + "]" }
        if let fields = value.fields { return "{" + fields.sorted { $0.key < $1.key }.map { NativeRPCValue.string($0.key).compact + ":" + stable($0.value) }.joined(separator: ",") + "}" }
        return value.compact
    }
    private static func disagrees(row: NativeRPCValue, manifest: NativeRPCValue) -> String? {
        if row["kind"] != manifest["kind"] { return "The store listed this as a \(row["kind"].string ?? "") and the download says it is a \(manifest["kind"].string ?? ""). Nothing was installed." }
        if row["version"] != manifest["version"] { return "The store listed version \(row["version"].string ?? "") and the download says \(manifest["version"].string ?? ""). Nothing was installed." }
        if !sameInstall(row["install"], manifest["install"]) { return "What the store said this would do and what the download does are not the same. Nothing was installed." }; return nil
    }
    private static func writeTree(_ root: URL, files: [BackendOSStoreArchive.File]) throws -> [Write] {
        var writes = [Write("dir", root.path)]
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for file in files {
                guard BackendOSStoreArchive.safePath(file.path) != nil else { throw NativeRPCError(code: "archive-refused", message: "The install tree contains a path this app will not write.") }
                let target = root.appendingPathComponent(file.path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try file.bytes.write(to: target); writes.append(Write("file", target.path))
                // Missing archive modes keep a readable default; strip special and write-for-others bits.
                let mode = file.mode == 0 ? 0o644 : file.mode & 0o755
                try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: target.path)
            }
            return writes
        } catch { throw TreeWriteFailure(writes: writes, cause: error) }
    }
    private static func writeAtomic(_ value: NativeRPCValue, file: URL) throws { try writeAtomic(try value.encodedJSON(pretty: true) + Data([10]), file: file) }
    private static func writeAtomic(_ bytes: Data, file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = URL(fileURLWithPath: file.path + ".\(getpid()).\(UUID().uuidString).tmp"); defer { try? FileManager.default.removeItem(at: temporary) }
        try bytes.write(to: temporary); guard rename(temporary.path, file.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
    public static func blockMarkers(_ name: String) -> (start: String, end: String) { ("<!-- terminaldeck-store \(name) -->", "<!-- /terminaldeck-store \(name) -->") }
    public static func stripBlock(_ text: String, marker: String) -> String {
        let markers = blockMarkers(marker)
        guard let start = text.range(of: markers.start), let end = text.range(of: markers.end, range: start.lowerBound..<text.endIndex) else { return text }
        let head = String(text[..<start.lowerBound]).replacingOccurrences(of: #"\n+$"#, with: "\n", options: .regularExpression)
        let tail = String(text[end.upperBound...]).replacingOccurrences(of: #"^\n+"#, with: "", options: .regularExpression)
        return (head + tail).replacingOccurrences(of: #"^\n+"#, with: "", options: .regularExpression)
    }
    public static func writeBlock(file: URL, marker: String, body: String, backups: URL?) throws {
        let exists = FileManager.default.fileExists(atPath: file.path), current = exists ? try String(contentsOf: file, encoding: .utf8) : ""
        if exists, let backups {
            let backup = backups.appendingPathComponent(file.path.replacingOccurrences(of: #"[^A-Za-z0-9._-]+"#, with: "_", options: .regularExpression))
            if !FileManager.default.fileExists(atPath: backup.path) { try? FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true); try? FileManager.default.copyItem(at: file, to: backup) }
        }
        let stripped = stripBlock(current, marker: marker), spacer = stripped.isEmpty || stripped.hasSuffix("\n\n") ? "" : stripped.hasSuffix("\n") ? "\n" : "\n\n", markers = blockMarkers(marker)
        try writeAtomic(Data((stripped + spacer + markers.start + "\n" + body + "\n" + markers.end + "\n").utf8), file: file)
    }
    public static func removeBlock(file: URL, marker: String) throws -> Bool {
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        let current = try String(contentsOf: file, encoding: .utf8), stripped = stripBlock(current, marker: marker)
        if current == stripped { return false }; try writeAtomic(Data(stripped.utf8), file: file); return true
    }
    private static func pruneEmpty(_ directory: URL) {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for entry in entries { let child = directory.appendingPathComponent(entry); if (try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).map({ $0.isDirectory == true && $0.isSymbolicLink != true }) == true { pruneEmpty(child) } }
        if (try? FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty) == true { _ = rmdir(directory.path) }
    }
    private static func rowFromRecord(_ record: NativeRPCValue) -> NativeRPCValue {
        var row = NativeRPCValue.object([])
        for key in ["id", "publisher", "kind", "name", "summary", "version", "licence", "category", "agents", "tier"] { row = row.setting(key, record[key]) }
        row = row.setting("listedBy", record["publisher"]).setting("cost", .string("free")).setting("costNote", .null).setting("delivery", .string("repo"))
            .setting("source", .object([.init("repo", record["repo"]), .init("commit", record["commit"]), .init("path", .string(".")), .init("host", .string(""))]))
            .setting("publishedAt", record["installedAt"]).setting("updatedAt", record["installedAt"])
        for key in ["tags", "platforms", "needs", "network"] { row = row.setting(key, .array([])) }
        for key in ["artifact", "install", "icon", "ai", "repoStats"] { row = row.setting(key, .null) }; return row
    }
    public static func fetchArtifact(_ raw: String, _ limit: Int) async -> Artifact {
        guard let parts = URLComponents(string: raw), let url = parts.url, let scheme = parts.scheme?.lowercased(), let host = parts.host?.lowercased() else { return Artifact(ok: false, message: "that is not a URL") }
        guard scheme == "https" || scheme == "http" && ["127.0.0.1", "localhost", "::1", "[::1]"].contains(host) else { return Artifact(ok: false, message: "this item can only be downloaded over https") }
        let config = URLSessionConfiguration.ephemeral; config.timeoutIntervalForRequest = 60; config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config); defer { session.invalidateAndCancel() }
        do {
            let (stream, response) = try await session.bytes(from: url)
            guard let response = response as? HTTPURLResponse else { return Artifact(ok: false, message: "the download failed") }
            guard (200..<300).contains(response.statusCode) else { return Artifact(ok: false, message: "the download answered \(response.statusCode)") }
            var data = Data()
            for try await byte in stream { guard data.count < limit else { return Artifact(ok: false, message: "the download is larger than this app will read") }; data.append(byte) }
            return Artifact(ok: true, bytes: data)
        } catch { return Artifact(ok: false, message: "the download failed: " + error.localizedDescription) }
    }
}

/// Native command implementation for Codex/Gemini. Claude uses the existing
/// MCP writer. The actual resolved provider binary and login PATH are reused.
public struct BackendOSStoreAgentRunner: Sendable {
    private let providers: BackendNativeProviders, runner: BackendCommandRunner, environment: [String: String], home: String
    public init(providers: BackendNativeProviders, runner: BackendCommandRunner, environment: [String: String], home: String) { self.providers = providers; self.runner = runner; self.environment = environment; self.home = home }
    public func run(agent: String, arguments: [String]) async -> NativeRPCValue {
        do {
            let path = try await providers.loginPath(), binary = await providers.resolveBinary(agent, path: path)
            guard let command = binary.runnable else { return .object([.init("ok", .bool(false)), .init("message", .string("\(CodingAICatalog.label(agent))’s command line tool could not be found, and it is what writes this configuration. Install it, then try again."))]) }
            var environment = self.environment; environment["PATH"] = path
            let output = try await runner.run(command: command, arguments: arguments, environment: environment, cwd: home, timeoutMilliseconds: 30_000)
            let said = output.output.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = said.isEmpty && !output.succeeded ? (output.timedOut ? "Command timed out after 30000ms" : output.outputLimited ? "Command output exceeded the supported size" : "Command failed") : said
            return .object([.init("ok", .bool(output.succeeded)), .init("message", .string(message))])
        } catch { return .object([.init("ok", .bool(false)), .init("message", .string(error.localizedDescription))]) }
    }
}
