import Darwin
import Foundation
import TerminalDeckNativeCore

/// The same declared instruction roots as I09. Caches, trash, links and runtime
/// files keep their exclusion; secret bytes go through the existing sealed parts.
public enum BackendCloudInstructionSecrets {
    public static func token(_ identity: String) -> String { BackendCloudBrainFilesNames.token(identity) }
    public static func identity(_ token: String) -> String? { BackendCloudBrainFilesNames.untoken(token) }
    /// fix9 join (C46): whether a path is still one this sealed store holds, by its path alone: key-named files, saved
    /// private work, and the setup and guard files whose text is checked. An ordinary skill, rules or asset file is not
    /// (it travels on the plain path); a sealed record of it from 0.23.7.8 is never placed. Hoot's own file stays.
    public static func sealedScope(_ path: PortablePath) -> Bool {
        guard path.anchor == .project, let project = path.projectId, !path.segments.isEmpty else { return true }
        let kind = project.hasPrefix("ai-") ? CloudBootFilesPlaceKind(rawValue: String(project.dropFirst(3))) ?? .project : .project
        let relative = path.segments.joined(separator: "/")
        let name = path.segments[path.segments.count - 1].lowercased()
        return CloudBootFilesRules.neverTravels(name) || name == ".env" || name.hasPrefix(".env.")
            || CloudBootFilesRules.privateWork(kind: kind, relative: relative) || CloudBootFilesRules.secretChecked(kind: kind, relative: relative)
    }
    private struct Cached: Sendable {
        let stamp: BackendCloudBootFilesLooks.Stamp
        let secret: Bool
    }
    /// Classification is reused while the disk identity, size and both times
    /// agree. An idle capture does not re-read and re-scan every skill asset.
    /// SV4: also for his own file with more than one name (Claude keeps its edit history so: 522 files, 5.8 MB, read again
    /// at every look). A write through another name and a name added or removed move the file's times, so they are seen.
    public actor Inventory {
        private var cache: [String: Cached] = [:]
        private var saidUnreadable = 0
        /// How many files the next look answers without reading them, while they stay as they are.
        var kept: Int { cache.count }
        public init() {}
        public func files(places: [BackendCloudBootFilesPlace], hootRoot: URL, home: URL? = nil) throws -> [String] {
            var unreadable = 0
            let found = try BackendCloudInstructionSecrets.scan(places: places, hootRoot: hootRoot, home: home, cache: &cache, unreadable: &unreadable)
            // fix9 C30: one plain line when the count changes, a number only (never a name or a path).
            if unreadable != saidUnreadable {
                saidUnreadable = unreadable
                if unreadable > 0 {
                    CloudSyncDiagnostics.shared.info("private AI work: \(unreadable) " + (unreadable == 1 ? "file cannot be read; it is" : "files cannot be read; they are") + " left out, the other files go on")
                }
            }
            return found
        }
    }
    public static func files(places: [BackendCloudBootFilesPlace], hootRoot: URL, home: URL? = nil) throws -> [String] {
        var cache: [String: Cached] = [:], unreadable = 0
        return try scan(places: places, hootRoot: hootRoot, home: home, cache: &cache, unreadable: &unreadable)
    }
    private static func keyNamed(_ relative: String) -> Bool {
        let name = (relative as NSString).lastPathComponent.lowercased()
        return CloudBootFilesRules.neverTravels(name) || name == ".env" || name.hasPrefix(".env.")
    }
    /// The rules that ask only the kind of place and the path.
    private static func mayHold(kind: CloudBootFilesPlaceKind, relative: String) -> Bool {
        guard !CloudBootFilesRules.appsOwn(kind: kind, relative: relative),
            !CloudBootFilesRules.settingsFile(kind: kind, relative: relative) else { return false }
        let name = (relative as NSString).lastPathComponent.lowercased()
        if name.contains(".local.") || name.hasSuffix(".local") { return false }
        if [".lock", ".pid", ".sock", ".socket"].contains(where: name.hasSuffix) { return false }
        return keyNamed(relative) || CloudBootFilesRules.refusal(kind: kind, relative: relative) == nil
    }
    private static func scan(places: [BackendCloudBootFilesPlace], hootRoot: URL, home: URL?, cache: inout [String: Cached], unreadable: inout Int) throws -> [String] {
        var result: [String] = []
        for place in places where place.kind != .project || place.chosen {
            guard CloudProjectFoldersRules.realFolder(place.root) else { continue }
            let caches: [String]
            switch place.kind {
            case .codex: caches = ["plugins/cache/**"]
            case .claude: caches = ["plugins/plugin-directory-cache*"]
            case .project: caches = [".codex/plugins/cache/**", ".claude/plugins/plugin-directory-cache*"]
            case .gemini, .agents: caches = []
            }
            let excludes = BackendCloudBrainFilesNames.locks + caches +
                CloudBootFilesRules.rebuildableFolderNames.map { "**/" + $0 + "/**" } + ["**/.trash/**"]
            let walk = BackendCloudBrainFilesMemory.shared.run(.init(sourceId: place.sourceId, root: place.root,
                include: CloudBootFilesRules.patterns(place.kind), exclude: excludes, projection: .archiveOnly("sealed instructions")), namesOnly: true)
            guard walk.reliable else { throw CloudFailure.unavailable }
            for relative in walk.files {
                let local = place.root.path + "/" + relative, slot = place.kind.rawValue + "\u{0}" + local
                let held = cache[slot]
                // Idle load (31 Dec): a file with a kept answer passed these rules before; they speak of its kind and path only.
                if held == nil, !mayHold(kind: place.kind, relative: relative) { continue }
                // fix9 C38: a key file inside a project folder belongs to key-files (it walks every project folder); one
                // file kept as two Cloud items came back after an "Everywhere" delete of either.
                if place.kind == .project, BackendArrivalKeys.keyFilesClaim(relative: relative, root: place.root) { continue }
                var info = stat()
                let stamped = lstat(local, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && BackendCloudBootFilesDisk.oneName(info)
                let stamp = BackendCloudBootFilesLooks.Stamp(info)
                if stamped, let known = held, known.stamp == stamp {
                    if known.secret { result.append(local) }
                    continue
                }
                switch BackendCloudBootFilesDisk.read(root: place.root, relative: relative) {
                case .absent: continue
                case .blocked("link"), .blocked("in-the-way"): continue
                // fix9 C30: a file that cannot be read is left out by itself (it is still there, so nothing reads as
                // deleted); before, one such file stopped every private file from travelling.
                case .blocked: unreadable += 1; continue
                case .file(let bytes):
                    let secret = keyNamed(relative) || CloudBootFilesRules.privateWork(kind: place.kind, relative: relative) || BackendCloudBootFilesDisk.setupHoldsSecret(kind: place.kind, relative: relative, bytes: bytes)
                    var after = stat()
                    if stamped, lstat(local, &after) == 0, BackendCloudBootFilesLooks.Stamp(after) == stamp {
                        cache[slot] = Cached(stamp: stamp, secret: secret)
                    }
                    if secret { result.append(local) }
                }
            }
        }
        switch BackendCloudBootFilesDisk.read(root: hootRoot, relative: "CLAUDE.md") {
        case .file: result.append(hootRoot.appendingPathComponent("CLAUDE.md").path)
        case .absent, .blocked("unreachable"), .blocked("link"): break
        case .blocked: unreadable += 1
        }
        // User identity/preferences travel in sealed storage too. Authentication
        // stores such as gh/hosts.yml retain their existing credential owner.
        if let home {
            for relative in [".gitconfig", ".config/gh/config.yml"] {
                switch BackendCloudBootFilesDisk.read(root: home, relative: relative) {
                case .file: result.append(home.appendingPathComponent(relative).path)
                // 31 Dec: a dotfiles manager's ~/.gitconfig is a link; the file behind it travels (`linkLook`).
                case .blocked("link") where BackendCloudLooseKeyFiles.fileBehind(link: home.appendingPathComponent(relative).path) != nil:
                    result.append(home.appendingPathComponent(relative).path)
                case .absent, .blocked("unreachable"), .blocked("link"): break
                case .blocked: unreadable += 1
                }
            }
        }
        return Array(Set(result)).sorted()
    }
}
