import Foundation

/// Inventory row I09: instructions and the original assets an AI session boots from.
/// Pure rules only; nothing here opens a file. The same rules are used when this Mac reads its own folders, when a
/// record arrives, and again at the moment a file is written. In plain words: `macos/night/codex/cloud-files-scope.md`.
public enum CloudBootFilesFormat {
    public static let inventoryRow = "I09"
    /// The file engine's own lower-case name for this row. Nothing else sends or admits records under it.
    public static var domain: String { CloudBrainFilesFormat.domain(inventoryRow) }
    /// The released part engine carries original assets without an owner-imposed size cap.
    public static let maximumFileBytes = Int.max
    public static let maximumFilesPerPlace = Int.max
    public static let maximumFolderDepth = 128
    public static let maximumPathBytes = 512
    /// A project has ONE folder per Mac in this version; every record of a project names it so.
    public static let projectRoot = "primary"
}

/// Where boot files live: a project's folder, or the settings folder ("home") of one AI account.
public enum CloudBootFilesPlaceKind: String, Codable, Sendable, CaseIterable {
    case project, claude, codex, gemini, agents
}

/// Why a path is not a boot file. Each is a refusal for a record and an exclusion (or a gap) for a local file.
public enum CloudBootFilesRefusal: String, Codable, Sendable, CaseIterable {
    case path
    case notListed = "not-listed"
    case hidden
    case never
    case rebuildable
    public var sentence: String {
        switch self {
        case .path: return "Refused: the file's path is not one plain path inside its folder."
        case .notListed: return "Refused: not a boot file. Only instruction files, agents, skills and commands travel."
        case .hidden: return "Refused: hidden files never travel."
        case .never: return "Refused: this file belongs to one Mac or uses saved passwords; it never travels as an ordinary instruction file."
        case .rebuildable: return "Refused: installed packages, and an AI app's own bin and download cache, are not boot files."
        }
    }
}

/// What to do with one path, decided from three fingerprints only.
public enum CloudBootFilesStep: String, Sendable, Equatable {
    /// The folder and this Mac's Cloud copy agree.
    case nothing
    /// A new or edited local file: it becomes this Mac's newest version.
    case captureLocal
    /// The file was removed here: recorded as removed (other Macs list it; they never remove it).
    case captureRemoval
    /// A version from Cloud over nothing, or over the very bytes this Mac last saw: written.
    case write
    /// The same, but the file can run a command or grant tools: listed, written only when the person accepts it here.
    case needsAccept
    /// The local file was removed here and a version arrived: it stays removed; the arrived version is kept and
    /// listed. Removals are not part of the one rule's first slice (14 Nov), so this stays as it was.
    case keepBoth
    /// The one rule (owner, 14 Nov): both changed, this Mac's version is newer. It is recorded as the newest version
    /// and travels; the arrived one is kept 30 days on this Mac.
    case useLocal
    /// The one rule: both changed, the arrived version is newer. It is written over this Mac's file (only if the file
    /// still holds the bytes just read); this Mac's version is kept 30 days and one line says so.
    case useArrived
}

/// Which of two versions of one file is used everywhere.
public enum CloudBootFilesNewest: String, Sendable, Equatable { case local, arrived }

/// One version's place in time, for the one rule. `at` is the version's own stamp: for a version another device made, the
/// time that travelled with it; for this Mac's file not yet recorded, its modification time.
public struct CloudBootFilesVersionTime: Sendable, Equatable {
    public let at: Int64
    /// Device id of the Mac that made it. Only breaks an exact tie.
    public let device: String
    /// Rule J: the first saved copy of a Mac that never held this file's Cloud history (no parent version). It loses
    /// to a version that is part of that history, so a joining or rebuilt Mac never overwrites the account.
    public let firstCopy: Bool
    public init(at: Int64, device: String, firstCopy: Bool = false) { self.at = at; self.device = device; self.firstCopy = firstCopy }
}

public enum CloudBootFilesRules {
    // MARK: The list

    /// Files at the top of the place, by exact name.
    public static func files(_ kind: CloudBootFilesPlaceKind) -> [String] {
        switch kind {
        case .project: return ["CLAUDE.md", "AGENTS.md", "GEMINI.md"]
        case .claude: return ["CLAUDE.md"]
        case .codex: return ["AGENTS.md", "transcription-history.jsonl"]
        case .gemini: return ["GEMINI.md"]
        case .agents: return []
        }
    }
    /// Folders of the place whose text files travel, by exact path.
    public static func folders(_ kind: CloudBootFilesPlaceKind) -> [String] {
        switch kind {
        // Setup travels (Asad, 19 Nov: "the guard should be traveling"): the hooks, rules and each AI's agents too, and
        // the whole shared `.agents` folder (Codex and Gemini read skills from `.agents/skills`).
        case .project: return [".claude/agents", ".claude/skills", ".claude/commands", ".claude/hooks", ".claude/rules", ".agents",
                               ".codex/agents", ".codex/skills", ".codex/rules", ".codex/plugins", ".claude/plugins",
                               ".gemini/agents", ".gemini/commands", ".gemini/hooks", ".gemini/skills", ".gemini/extensions"]
        case .claude: return ["agents", "skills", "commands", "rules", "hooks", "plugins", "plans", "tasks", "file-history", "scheduled-tasks", "agent-memory-local", "uploads"]
        case .codex: return ["skills", "agents", "rules", "plugins", "automations", "plans", "tasks", "file-history", "dictation-history", "visualizations", "pets"]
        case .gemini: return ["skills", "agents", "commands", "hooks", "extensions"]
        case .agents: return ["skills"]
        }
    }
    /// Setup files of the place by exact path: each AI's project settings (where its hooks, the guards, live) and the
    /// project's Codex configuration. They travel like any boot file; one that holds a password or key stays on its Mac
    /// (`setupHoldsSecret`, asked on the sending Mac and again at the moment of writing).
    public static func setupFiles(_ kind: CloudBootFilesPlaceKind) -> [String] {
        switch kind {
        case .project: return [".claude/settings.json", ".codex/hooks.json", ".codex/config.toml", ".gemini/settings.json"]
        case .claude: return ["settings.json", "launch.json"]
        case .gemini: return ["settings.json"]
        case .codex: return ["config.toml", "hooks.json"]
        case .agents: return []
        }
    }
    /// Saved work can contain original source edits and private prompts. It always
    /// uses sealed file parts, including files whose names do not mention secrets.
    public static func privateWork(kind: CloudBootFilesPlaceKind, relative: String) -> Bool {
        let first = relative.split(separator: "/").first.map(String.init) ?? ""
        switch kind {
        case .claude: return ["plans", "tasks", "file-history", "scheduled-tasks", "agent-memory-local", "uploads"].contains(first)
        case .codex: return ["automations", "plans", "tasks", "file-history", "dictation-history", "visualizations", "pets", "transcription-history.jsonl"].contains(first)
        case .project, .gemini, .agents: return false
        }
    }
    public static let portableSetupNames: Set<String> = ["settings.json", "hooks.json", "config.toml", "mcp.json", "mcp_config.json", "mcp-config.json", ".mcp.json", "permissions.json", "plugin.json", "gemini-extension.json"]
    public static func assetPath(_ relative: String) -> Bool {
        let parts = relative.split(separator: "/").map(String.init)
        return ["skills", "plugins", "extensions"].contains { parts.contains($0) }
    }
    public static func settingsFile(kind: CloudBootFilesPlaceKind, relative: String) -> Bool {
        setupFiles(kind).contains(relative) || (assetPath(relative) && portableSetupNames.contains(relative.split(separator: "/").last?.lowercased() ?? ""))
    }
    /// Paths whose content is checked for secrets before they travel: the setup files and everything under the hook folders
    /// and the Codex folder (scripts and settings, where a key is most likely to be written).
    /// The released rule: setup files and guard folders only; an ordinary skill, rules or asset file is never held back.
    /// Each AI home follows the same rule as that AI's folder inside a project.
    public static func secretChecked(kind: CloudBootFilesPlaceKind, relative: String) -> Bool {
        if setupFiles(kind).contains(where: { same($0, relative) }) || settingsFile(kind: kind, relative: relative) { return true }
        switch kind {
        case .project: return [".claude/hooks/", ".claude/rules/", ".codex/", ".gemini/hooks/", ".gemini/commands/"].contains { relative.hasPrefix($0) }
        case .claude: return ["hooks/", "rules/"].contains { relative.hasPrefix($0) }
        case .codex: return relative != "AGENTS.md"
        case .gemini: return ["hooks/", "commands/"].contains { relative.hasPrefix($0) }
        case .agents: return false
        }
    }
    /// The same list as patterns, for the file engine's own check of a record's path.
    public static func patterns(_ kind: CloudBootFilesPlaceKind) -> [String] { files(kind) + setupFiles(kind) + folders(kind).map { $0 + "/**" } }

    /// Settings, hooks, MCP, permissions and sign-in files, by name (letter case ignored), also inside a listed folder.
    public static let neverFileNames: Set<String> = [
        "settings.json", "settings.local.json", "managed-settings.json", "hooks.json", "mcp.json", "mcp_config.json", "mcp-config.json",
        "config.toml", "permissions.json", "auth.json", "credentials.json", "oauth_creds.json", "google_accounts.json",
        "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519"
    ]
    /// Key material, environment files, and the running-state files lane A's engine leaves out of every file row.
    public static let neverFileEndings = [".pem", ".key", ".p12", ".pfx", ".p8", ".jks", ".keystore", ".ppk", ".keychain", ".keychain-db", ".env",
                                          ".lock", ".pid", ".sock", ".socket"]
    /// Parts of a name that mark a secret (security review S1): `token.json`, `secrets.yaml`, `apikey.txt`,
    /// `service-account-x.json`, `my-password.md`, `prod.env.local`. A harmless file with such a name stays on its
    /// Mac and is named among the exclusions: over-matching is the safe direction.
    public static let neverNameParts = ["credential", "secret", "token", "apikey", "api_key", "api-key", "service-account", "service_account",
                                        "password", "passwd", "private_key", "private-key", ".env."]
    /// Name beginnings of SSH and similar keys: `id_rsa`, `id_ed25519.pub`, `id_anything`.
    public static let neverNamePrefixes = ["id_"]
    public static let neverFolderNames: Set<String> = ["hooks"]
    public static let rebuildableFolderNames: Set<String> = ["node_modules", "__pycache__", "venv", ".git"]

    // MARK: What an AI app keeps for itself

    /// 14 Dec (Decker, SYNC-DRAIN.md): what an AI app writes for itself inside its skills and plugins folders is not his
    /// data and never travels; the app makes it again by itself. Before, the asset-folder exception for hidden names let
    /// it through, and 35,600 copies (1.13 GB) waited in the MacBook's send queue. Exactly:
    /// - a bin folder named `.trash` anywhere (Claude's `skills/.trash` and `plugins/.trash`);
    /// - Codex's plugin download cache: `plugins/cache/` in a Codex home, `.codex/plugins/cache/` in a project;
    /// - Claude's plugin directory cache: `plugins/plugin-directory-cache*` in a Claude home, `.claude/plugins/…` in a project.
    /// 31 Dec (sweep row 35): and Claude's running marks in its plugins and skills folders, in a Claude home and in `.claude/`
    /// of a project. On the Mac mini they were 2,667 of 27,744 files and 1,929 of 18,124 versions sent:
    /// - `.in_use/<process number>`: which running session uses a plugin; says nothing on another Mac;
    /// - `plugins/marketplaces/<name>.staging/`: a download that has not taken its place yet (the marketplace itself travels);
    /// - `.last-complete-round`, `plugins/.last_inuse_sweep`, `plugins/install-counts-cache.json`: when it last looked.
    /// His skills, synced skills and plugins, marketplaces, agents, rules and every instruction file still travel.
    public static func appsOwn(kind: CloudBootFilesPlaceKind, relative: String) -> Bool {
        guard let pieces = parts(relative) else { return false }
        return appsOwn(kind: kind, pieces)
    }
    /// The same for a FOLDER at `relative`: true when nothing below it travels (the walk does not go in).
    public static func appsOwnFolder(kind: CloudBootFilesPlaceKind, relative: String) -> Bool {
        guard let pieces = parts(relative) else { return false }
        return appsOwnFolders(kind: kind, pieces[...])
    }
    static func appsOwn(kind: CloudBootFilesPlaceKind, _ pieces: [String]) -> Bool {
        guard let last = pieces.last else { return false }
        if appsOwnFolders(kind: kind, pieces.dropLast()) { return true }
        let claudePlugins: [String]? = kind == .claude ? ["plugins"] : kind == .project ? [".claude", "plugins"] : nil
        guard let lead = claudePlugins else { return false }
        if same(last, ".last-complete-round") {
            let below = claudeOwn(kind: kind, pieces)
            return below.count == 4 && same(below[below.startIndex + 1], "synced")
        }
        guard pieces.count == lead.count + 1, zip(lead, pieces).allSatisfy({ same($0, $1) }) else { return false }
        return last.lowercased().hasPrefix("plugin-directory-cache") || same(last, ".last_inuse_sweep") || same(last, "install-counts-cache.json")
    }
    /// The part of a path from Claude's `plugins` or `skills` folder on; empty when it is not in one.
    private static func claudeOwn(kind: CloudBootFilesPlaceKind, _ pieces: [String]) -> ArraySlice<String> {
        let below: ArraySlice<String>
        switch kind {
        case .claude: below = pieces[...]
        case .project: below = pieces.first.map { same($0, ".claude") } == true ? pieces.dropFirst() : []
        default: below = []
        }
        return below.first.map { same($0, "plugins") || same($0, "skills") } == true ? below : []
    }
    static func appsOwnFolders(kind: CloudBootFilesPlaceKind, _ folders: ArraySlice<String>) -> Bool {
        if folders.contains(where: { $0.lowercased() == ".trash" }) { return true }
        let claude = claudeOwn(kind: kind, Array(folders))
        if claude.contains(where: { same($0, ".in_use") }) { return true }
        if claude.count >= 3, same(claude[claude.startIndex], "plugins"), same(claude[claude.startIndex + 1], "marketplaces"),
           claude[claude.startIndex + 2].hasSuffix(".staging") { return true }
        let codexCache: [String]? = kind == .codex ? ["plugins", "cache"] : kind == .project ? [".codex", "plugins", "cache"] : nil
        guard let lead = codexCache, folders.count >= lead.count else { return false }
        return zip(lead, folders).allSatisfy { same($0, $1) }
    }
    /// A queued record of this row (`file/project/<id>/<path>` or `file/home/<provider>/<id>/<path>`) whose path is one of
    /// the above. Used once per start to take such copies out of the send queue (`CloudSyncEngine.leaveOutQueued`).
    public static func appsOwnRecord(_ recordId: String) -> Bool {
        guard let fields = parts(recordId), fields.count >= 4, same(fields[0], "file") else { return false }
        let kind: CloudBootFilesPlaceKind?, head: Int
        if same(fields[1], "project") { kind = .project; head = 3 }
        else if same(fields[1], "home") { kind = CloudBootFilesPlaceKind(rawValue: fields[2]).flatMap { $0 == .project ? nil : $0 }; head = 4 }
        else { return false }
        guard let kind, fields.count > head else { return false }
        return appsOwn(kind: kind, Array(fields[head...]))
    }

    /// What is left out on purpose, named. Shown with coverage; never a gap.
    public static let exclusions = [
        "AI settings, guards and plugin configuration travel; passwords and keys use saved passwords, together with MCP servers.",
        "Files named for one Mac only (\"local\" in the name) stay on that Mac.",
        "Sign-ins and credential files use saved passwords.",
        // fix11 D19: plain words, and no "stays on its Mac" (his rule: every kind of his travels).
        "Saved plans, tasks and edit history travel with saved passwords.",
        "Private files travel with saved passwords, exactly as they are."
    ]

    // MARK: Paths

    static func same(_ left: String, _ right: String) -> Bool { left.utf8.elementsEqual(right.utf8) }

    /// The parts of a path, split at every slash BYTE. nil when a mark attached to a slash would give the same text
    /// two readings (Swift compares whole characters; the disk compares bytes).
    public static func parts(_ path: String) -> [String]? {
        let byBytes = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        guard byBytes.count == path.split(separator: "/", omittingEmptySubsequences: false).count else { return nil }
        return byBytes
    }

    private static func plain(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        if value < 0x20 || (0x7f...0x9f).contains(value) || scalar == "\\" { return false }
        // Invisible and direction characters: a name must read the way it is spelled.
        if (0x200b...0x200f).contains(value) || (0x202a...0x202e).contains(value) || (0x2060...0x2069).contains(value) || value == 0xfeff { return false }
        return true
    }

    /// One plain spelling of a path below a folder: no way up or out, no second spelling of the same name.
    public static func cleanRelative(_ relative: String) -> Bool {
        guard !relative.isEmpty, relative.utf8.count <= CloudBootFilesFormat.maximumPathBytes, relative.unicodeScalars.allSatisfy(plain) else { return false }
        // Accented letters in the composed form only. Compared as bytes: Swift's == calls both forms equal.
        guard same(relative, relative.precomposedStringWithCanonicalMapping), let pieces = parts(relative) else { return false }
        return pieces.allSatisfy { !$0.isEmpty && !same($0, ".") && !same($0, "..") && $0.utf8.count <= 255 }
    }

    /// The app's one never-send list by file name (keys, environment, sign-in and settings files), for every kind of
    /// file that travels (lane L3: the Cloud folder uses it too). Letter case ignored.
    public static func neverTravels(_ name: String) -> Bool { neverFile(name.lowercased()) }
    static func neverFile(_ lowerName: String) -> Bool {
        if neverFileNames.contains(lowerName) || neverFileEndings.contains(where: { lowerName.hasSuffix($0) }) { return true }
        return neverNameParts.contains(where: { lowerName.contains($0) }) || neverNamePrefixes.contains(where: { lowerName.hasPrefix($0) })
    }

    /// nil when `relative` is a boot file of this kind of place. Letter case counts for the listed names
    /// (`.Claude/skills` is not `.claude/skills`); it is ignored for the names that never travel.
    public static func refusal(kind: CloudBootFilesPlaceKind, relative: String) -> CloudBootFilesRefusal? {
        guard cleanRelative(relative), let pieces = parts(relative) else { return .path }
        if appsOwn(kind: kind, pieces) { return .rebuildable }
        // One Mac's own files by name (`settings.local.json`, `CLAUDE.local.md`, `x.local`): never travel.
        if let last = pieces.last?.lowercased(), last.contains(".local.") || last.hasSuffix(".local") { return .never }
        if pieces.count == 1, files(kind).contains(where: { same($0, pieces[0]) }) { return nil }
        if setupFiles(kind).contains(where: { same($0, relative) }) { return nil }
        var below: [String]?
        for folder in folders(kind) {
            let lead = folder.split(separator: "/").map(String.init)
            if pieces.count > lead.count, zip(lead, pieces).allSatisfy({ same($0, $1) }) { below = Array(pieces.dropFirst(lead.count)); break }
        }
        guard let rest = below else { return .notListed }
        for (offset, name) in rest.enumerated() {
            if name.utf8.first == UInt8(ascii: ".") {
                if lowerHidden(name) || (!assetPath(relative) && ![".system", ".claude-plugin"].contains(name)) { return .hidden }
            }
            let lower = name.lowercased()
            if offset < rest.count - 1 {
                if neverFolderNames.contains(lower), !assetPath(relative) { return .never }
                if rebuildableFolderNames.contains(lower) { return .rebuildable }
            } else if neverFile(lower), !settingsFile(kind: kind, relative: relative) { return .never }
        }
        return nil
    }

    private static func lowerHidden(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == ".git" || lower == ".env" || lower.hasPrefix(".env.") || lower == ".ds_store" || lower.hasPrefix(".terminaldeck-") || lower.hasPrefix(".td-cloud-")
    }

    /// Text: valid UTF-8 with no zero byte.
    public static func isText(_ bytes: Data) -> Bool { !bytes.contains(0) && String(data: bytes, encoding: .utf8) != nil }

    /// Top-level instructions remain text; files inside instruction folders keep their original bytes.
    public static func acceptsContent(kind: CloudBootFilesPlaceKind, relative: String, bytes: Data) -> Bool {
        if isText(bytes) { return true }
        // All files below an instruction folder keep their original bytes. Top-level
        // instruction documents remain text. Name, cache and link checks still apply.
        return relative.contains("/") && refusal(kind: kind, relative: relative) == nil
    }

    // MARK: The decision

    /// `local` = the file in the folder, `copy` = this Mac's copy of the Cloud's newest version, `base` = the bytes
    /// both last agreed on (nil = never, or the file did not exist). Fingerprints only; nil = no file.
    /// The caller passes `local == nil` only when it SAW that the file is absent (never for "could not read").
    /// `newest`: when both changed, which one the one rule picks (`newest(local:arrived:now:)`); nil when the
    /// times could not be read, and then both are kept as before. `runs`/`accepted` apply to whatever would be written.
    public static func step(local: String?, copy: String?, base: String?, runs: Bool, accepted: Bool,
                            newest: CloudBootFilesNewest? = nil) -> CloudBootFilesStep {
        if local == copy { return .nothing }
        // Nothing arrived since both last agreed: whatever differs is this Mac's own change.
        guard let copy else { return .captureLocal }
        if copy == base { return local == nil ? .captureRemoval : .captureLocal }
        // A version arrived. It may replace only what this Mac last saw (or nothing at all).
        if local == base { return runs && !accepted ? .needsAccept : .write }
        // Both changed. A removal here is left as it was (not in this slice).
        guard local != nil, let newest else { return .keepBoth }
        if newest == .local { return .useLocal }
        // A file that can run a command waits for the person only under "Ask me for each new device" (`accepted`).
        return runs && !accepted ? .needsAccept : .useArrived
    }

    // MARK: The one rule (owner, 14 Nov): the newest change is used on every device

    /// How long the older version is kept on each device.
    public static let keptFor: Int64 = 30 * 24 * 3_600_000

    /// A file's time when its version is MADE, never later than now and never earlier than the version it was made on
    /// top of (that one capped at now too, so a parent stamped in the future by a wrong clock is not inherited). So a
    /// wrong clock cannot win by being ahead, and an edit made offline at 10:00 does not beat an 11:00 edit because its
    /// Mac reconnected later (the time is when the file was changed, not when it was sent).
    public static func clamp(_ at: Int64, agreedAt: Int64?, now: Int64) -> Int64 {
        max(min(at, now), min(agreedAt ?? at, now))
    }

    /// The one rule for two versions of one file that were made apart (neither on top of the other). Rule J first:
    /// a first saved copy loses to a version with history. Then the later time wins; an exact tie goes to the larger
    /// device id, then to `arrived` (every Mac decides the same way, since both see the same two pairs).
    /// Each time is the version's own stamp, already bounded below when it was made (`clamp`); here it is only capped
    /// at now. The agreed version's time is NOT applied again here: a parent with a future stamp would otherwise raise
    /// both to "now" and leave every clash to the device order.
    public static func newest(local: CloudBootFilesVersionTime, arrived: CloudBootFilesVersionTime, now: Int64) -> CloudBootFilesNewest {
        if local.firstCopy != arrived.firstCopy { return local.firstCopy ? .arrived : .local }
        let mine = min(local.at, now), theirs = min(arrived.at, now)
        if mine != theirs { return mine > theirs ? .local : .arrived }
        return local.device.lowercased() > arrived.device.lowercased() ? .local : .arrived
    }

    /// Whether rule J counts a version without history as a first saved copy. 14 Dec (MacBook, 0.23.6.7): after this
    /// kind's damaged state folder was set aside, the fresh owner recorded every file this Mac already held again,
    /// without history, and rule J let ANY version from another device win over them, even a three-week-older one
    /// (the Mac mini's 20 Nov CLAUDE.md over his 12 Dec one). On a Mac that started fresh, NEITHER side of a pair counts
    /// as a first copy: only the time decides (`newest`). Review M1: clearing only this Mac's side let his older file
    /// beat another Mac's newer first copy. A Mac whose state was never set aside keeps rule J.
    public static func firstCopy(parentless: Bool, startedFresh: Bool) -> Bool {
        parentless && !startedFresh
    }

    /// AI instruction files go NEWEST WINS (Asad, 14 Dec: "i go with your recommendation yes, for ai instruction files").
    /// Rule J does not apply to them: a file of this Mac that is newer (by its time) than the account's version wins
    /// even as a first saved copy, here and on every other Mac (each decides the same pair the same way), and an older
    /// one never wins, whatever history it has. The older version is kept 30 days, as always. Every other kind keeps
    /// `newest` with rule J.
    public static func newestInstructionFile(local: CloudBootFilesVersionTime, arrived: CloudBootFilesVersionTime, now: Int64) -> CloudBootFilesNewest {
        newest(local: .init(at: local.at, device: local.device), arrived: .init(at: arrived.at, device: arrived.device), now: now)
    }
}
