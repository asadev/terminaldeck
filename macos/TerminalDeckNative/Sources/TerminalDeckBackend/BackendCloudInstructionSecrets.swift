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
    public actor Inventory {
        private var cache: [String: Cached] = [:]
        private var saidUnreadable = 0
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
            let walk = BackendCloudBrainFilesWalk.run(.init(sourceId: place.sourceId, root: place.root,
                include: CloudBootFilesRules.patterns(place.kind), exclude: excludes, projection: .archiveOnly("sealed instructions")))
            guard walk.reliable else { throw CloudFailure.unavailable }
            for relative in walk.files {
                guard !CloudBootFilesRules.appsOwn(kind: place.kind, relative: relative),
                    !CloudBootFilesRules.settingsFile(kind: place.kind, relative: relative) else { continue }
                let name = (relative as NSString).lastPathComponent.lowercased()
                if name.contains(".local.") || name.hasSuffix(".local") { continue }
                if [".lock", ".pid", ".sock", ".socket"].contains(where: name.hasSuffix) { continue }
                let named = CloudBootFilesRules.neverTravels(name) || name == ".env" || name.hasPrefix(".env.")
                guard named || CloudBootFilesRules.refusal(kind: place.kind, relative: relative) == nil else { continue }
                // fix9 C38: a key file inside a project folder belongs to key-files (it walks every project folder); one
                // file kept as two Cloud items came back after an "Everywhere" delete of either.
                if place.kind == .project, BackendArrivalKeys.keyFilesClaim(relative: relative, root: place.root) { continue }
                let local = place.root.appendingPathComponent(relative).path
                var info = stat()
                let stamped = lstat(local, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1
                let stamp = BackendCloudBootFilesLooks.Stamp(info)
                if stamped, let known = cache[local], known.stamp == stamp {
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
                    let secret = named || CloudBootFilesRules.privateWork(kind: place.kind, relative: relative) || BackendCloudBootFilesDisk.setupHoldsSecret(kind: place.kind, relative: relative, bytes: bytes)
                    var after = stat()
                    if stamped, lstat(local, &after) == 0, BackendCloudBootFilesLooks.Stamp(after) == stamp {
                        cache[local] = Cached(stamp: stamp, secret: secret)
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
                case .absent, .blocked("unreachable"), .blocked("link"): break
                case .blocked: unreadable += 1
                }
            }
        }
        return Array(Set(result)).sorted()
    }
}
