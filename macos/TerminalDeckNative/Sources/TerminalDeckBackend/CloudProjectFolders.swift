import Foundation
import Darwin
import CryptoKit
import TerminalDeckNativeCore

/// FOLDERS THAT TRAVEL WITH THE PROJECT (Asad, 19 Nov 2026: "the Commands and all this stuff should travel to all the
/// team notes, tools, logs, and other things also. Everything should be same ... So everything should travel. including
/// actually pictures and everything don't worry about cloud limits.").
///
/// Every top-level folder of every project on this Mac travels to every device of the account, all kinds of files, with
/// no size or day cap of ours. Left out only what is rebuilt or comes from git (code checkouts, `.git`, build outputs and
/// caches, installers, package folders, the .NET SDK), the system's own scratch files (`.DS_Store` and the like) and links.
/// Carried by the Cloud folder's owner (`BackendCloudFolder`, kind `CloudFileKind.projectFolders`, row I26) over many
/// roots (`CloudFolderRoots`): a record's path is `<project key>/<folder>/<path in it>`; the key is made from the
/// project's id, so every Mac places it in ITS folder of that project.
public enum CloudProjectFoldersRules {
    public static let inventoryRow = "I26"
    /// "Every Mac understands project-folder records" (`DeckMemoryStore.cloudFeatureAnnounce`); no dot allowed.
    public static let feature = "projectfolders"
    public static let format = 1
    /// The switch (this Mac's defaults). On unless someone set it off; nobody is asked.
    public static let switchKey = "cloud.projectFoldersTravel"
    public static func isOn(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: switchKey) as? Bool ?? true }

    /// An override (optional): one folder name per line in this file of the project (it travels with the project's
    /// instruction files). Absent: every top-level folder.
    public static let listFile = ".terminaldeck/travel-folders"
    /// What is rebuilt or comes from git: never travels, at any depth.
    public static let neverFolders: Set<String> = CloudFolderRules.rebuildableFolders.union(
        ["code", ".git", "build", "build-cache", "installers", "dist", ".next", ".turbo", ".cache", "dotnet", "dotnet-nuget", ".nuget",
         ".swiftpm", ".wrangler", "xcuserdata"])
    /// The ones that change all the time, directly in a project: macOS is asked to report nothing of them.
    public static let busyFolders = ["code", ".git", "node_modules", ".build", "build", "dist", "build-cache", "DerivedData"]
    /// Whether one of these changed paths may travel. `root`: the project's folder as the disk names it; only what lies below it
    /// is judged, so a project that itself lies in a folder named `code`, `build` or `dist` is like any other. No path at all, or
    /// one that is not below `root`: something changed, nobody knows what.
    static func travels(anyOf paths: [String], below root: String) -> Bool {
        if paths.isEmpty { return true }
        // Changes come folder by folder: the folder's answer is asked once.
        var folder: Substring?, never = false
        let start = root.utf8.count
        for path in paths {
            guard path.utf8.count > start, path.utf8.starts(with: root.utf8), path.utf8.dropFirst(start).first == UInt8(ascii: "/") else { return true }
            let inside = Substring(path.utf8.dropFirst(start))
            let cut = inside.utf8.lastIndex(of: UInt8(ascii: "/")) ?? inside.startIndex, above = inside[..<cut]
            if above != folder { folder = above; never = above.utf8.split(separator: UInt8(ascii: "/")).contains { neverFolders.contains(String(Substring($0)).lowercased()) } }
            if !never, !neverFolders.contains(inside[cut...].drop { $0 == "/" }.lowercased()) { return true }
        }
        return false
    }
    /// The system's own scratch files and half-written downloads.
    public static let junkNames: Set<String> = [".ds_store", ".localized", "icon\r", "thumbs.db", "desktop.ini", ".spotlight-v100", ".trashes", ".fseventsd"]
    public static let junkPrefixes = ["._", ".~lock", "~$", ".td-cloud-", ".terminaldeck-stage-"]
    public static let junkEndings = [".swp", ".swo", ".swx", ".crdownload", ".download", ".part", ".partial", ".icloud"]

    public static let exclusions = [
        "Every folder of your projects travels, with every kind of file.",
        "Left out: code checkouts, build outputs and caches, installers and package folders (they are made again on each device), and the system's own scratch files. Links inside registered roots keep their local targets."
    ]

    /// The key of a project in a record's path: "p" and 16 hex of the project's id. The same on every Mac.
    public static func key(projectId: String) -> String {
        "p" + SHA256.hash(data: Data(("td-project-folders\n" + projectId).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
    static func isKey(_ text: String) -> Bool {
        (text.utf8.count == 17 || (text.utf8.count == 55 && text.dropFirst(17).hasPrefix("-r") && UUID(uuidString: String(text.dropFirst(19))) != nil)) && text.hasPrefix("p") && text.dropFirst().prefix(16).allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }
    static func junk(_ lowerName: String) -> Bool {
        junkNames.contains(lowerName) || junkPrefixes.contains { lowerName.hasPrefix($0) } || junkEndings.contains { lowerName.hasSuffix($0) }
    }

    /// The top-level folders of this project that travel: every real folder (no link, not hidden, not on the never list),
    /// or the names in the override file. A folder that is a code checkout (it holds `.git`) never travels.
    public static func folders(projectRoot: URL) -> [String] {
        let fm = FileManager.default
        var names: [String]
        if let data = fm.contents(atPath: projectRoot.appendingPathComponent(listFile).path), let text = String(data: data, encoding: .utf8) {
            names = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        } else {
            names = ((try? fm.contentsOfDirectory(atPath: projectRoot.path)) ?? []).sorted()
        }
        var out: [String] = []
        for name in names where !name.contains("/") && !name.hasPrefix(".") && !neverFolders.contains(name.lowercased()) && !out.contains(name) {
            let url = projectRoot.appendingPathComponent(name, isDirectory: true)
            guard realFolder(url), !isCheckout(url) else { continue }
            out.append(name)
        }
        return out
    }
    public static func realFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }
    /// A folder with `.git` in it (a folder, or the file of a worktree) is a code checkout.
    public static func isCheckout(_ url: URL) -> Bool {
        checkoutMarker(url) == true
    }
    /// The same for a look over many folders, which has each one's path already.
    static func isCheckout(path: String) -> Bool {
        var info = stat()
        return lstat(path + "/.git", &info) == 0
    }

    /// A read error is distinct from an absent marker when deciding whether replay may touch a path.
    private static func checkoutMarker(_ url: URL) -> Bool? {
        var info = stat()
        if lstat(url.appendingPathComponent(".git").path, &info) == 0 { return true }
        return errno == ENOENT || errno == ENOTDIR ? false : nil
    }

    private enum GitFileVersion: Equatable {
        case absent
        case present(device: dev_t, inode: ino_t, size: off_t, changed: Int, nanoseconds: Int)

        static func at(_ url: URL) -> Self? {
            var info = stat()
            if lstat(url.path, &info) == 0 {
                return .present(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                    changed: info.st_ctimespec.tv_sec, nanoseconds: info.st_ctimespec.tv_nsec)
            }
            return errno == ENOENT ? Self.absent : nil
        }
    }

    fileprivate struct CheckoutVersion: Equatable {
        let root: URL
        let gitDir: URL?
        private let marker: GitFileVersion
        private let index: GitFileVersion
        private let head: GitFileVersion

        init?(root: URL, gitDir: URL?) {
            guard let marker = GitFileVersion.at(root.appendingPathComponent(".git")) else { return nil }
            self.root = root; self.gitDir = gitDir; self.marker = marker
            if let gitDir {
                guard marker != .absent,
                      GitFileVersion.at(gitDir.appendingPathComponent("index.lock")) == GitFileVersion.absent,
                      let index = GitFileVersion.at(gitDir.appendingPathComponent("index")),
                      let head = GitFileVersion.at(gitDir.appendingPathComponent("HEAD")), head != .absent else { return nil }
                self.index = index; self.head = head
            } else {
                guard marker == .absent else { return nil }
                index = .absent; head = .absent
            }
        }

        var isCurrent: Bool { Self(root: root, gitDir: gitDir) == self }
    }

    /// A decision over one checkout state. Reads and writes separated by a suspension must use the same decision.
    struct LocalPathPermission {
        fileprivate let version: CheckoutVersion?
        fileprivate let parents: [URL]

        func isCurrent(_ path: String, in roots: CloudFolderRoots) -> Bool {
            guard let version else { return !roots.isMany }
            return roots.locate(path)?.root == version.root && realFolder(version.root) && version.isCurrent
                && parents.allSatisfy { checkoutMarker($0) == false }
        }
    }

    /// Cache the index only while its identity, HEAD, and worktree marker stay the same.
    struct LocalPaths {
        private var indexes: [URL: (CheckoutVersion, Set<String>)] = [:]
        private var unavailable: Set<URL> = []

        mutating func allows(_ path: String, in roots: CloudFolderRoots) -> Bool {
            permission(path, in: roots) != nil
        }

        mutating func permission(_ path: String, in roots: CloudFolderRoots) -> LocalPathPermission? {
            guard roots.isMany else { return .init(version: nil, parents: []) }
            guard let place = roots.locate(path), realFolder(place.root),
                  let parts = CloudBootFilesRules.parts(place.relative) else { return nil }
            guard !unavailable.contains(place.root) else { return nil }
            let snapshot: (CheckoutVersion, Set<String>)
            if let saved = indexes[place.root], saved.0.isCurrent { snapshot = saved }
            else {
                guard let fresh = Self.index(at: place.root) else {
                    // All paths in this pass can defer together. A new pass reads the checkout again.
                    unavailable.insert(place.root)
                    indexes[place.root] = nil
                    return nil
                }
                snapshot = fresh
                indexes[place.root] = fresh
            }
            var parent = place.root, parents: [URL] = []
            var relative = ""
            for (offset, part) in parts.enumerated() {
                relative += (offset == 0 ? "" : "/") + part.lowercased()
                // An indexed directory entry may be a submodule.
                if snapshot.1.contains(relative) { return nil }
                if offset < parts.count - 1 {
                    parent.appendPathComponent(part, isDirectory: true)
                    guard checkoutMarker(parent) == false else { return nil }
                    parents.append(parent)
                }
            }
            return .init(version: snapshot.0, parents: parents)
        }

        private static func index(at root: URL) -> (CheckoutVersion, Set<String>)? {
            switch checkoutMarker(root) {
            case true?:
                guard let marker = GitFileVersion.at(root.appendingPathComponent(".git")),
                      let bytes = gitOutput(projectRoot: root, arguments: ["rev-parse", "--absolute-git-dir"]),
                      let directory = String(data: bytes, encoding: .utf8).map({ String($0.dropLast()) }), directory.hasPrefix("/"),
                      let before = CheckoutVersion(root: root, gitDir: URL(fileURLWithPath: directory)),
                      let tracked = trackedFiles(projectRoot: root), before.isCurrent,
                      GitFileVersion.at(root.appendingPathComponent(".git")) == marker else { return nil }
                return (before, Set(tracked.map { $0.lowercased() }))
            case false?:
                guard let before = CheckoutVersion(root: root, gitDir: nil) else { return nil }
                return (before, [])
            case nil: return nil
            }
        }
    }

    /// A project whose folder is itself a code checkout: tracked files never travel. A failed index read defers the look.
    public static func trackedFiles(projectRoot: URL) -> Set<String>? {
        gitOutput(projectRoot: projectRoot, arguments: ["ls-files", "-z", "--full-name"]).map { data in
            Set(data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) })
        }
    }

    private static func gitOutput(projectRoot: URL, arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", projectRoot.path] + arguments
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR"] { environment[key] = nil }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }

    /// Link originals use an owner-private path in the existing part engine. Released older
    /// readers refuse this hidden top-level scope rather than placing metadata as a user file.
    static let linkFolder = ".terminaldeck-link-originals"
    private static let linkAlphabet = Array("0123456789abcdefghijklmnopqrstuv".utf8)
    static func linkPath(key: String, relative: String) -> String {
        var token = "", buffer = 0, bits = 0
        for byte in relative.utf8 {
            buffer = (buffer << 8) | Int(byte); bits += 8
            while bits >= 5 {
                bits -= 5
                token.append(Character(UnicodeScalar(linkAlphabet[(buffer >> bits) & 31])))
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { token.append(Character(UnicodeScalar(linkAlphabet[(buffer << (5 - bits)) & 31]))) }
        let bytes = Array(token.utf8)
        let chunks = stride(from: 0, to: bytes.count, by: 120).map { String(decoding: bytes[$0..<min($0 + 120, bytes.count)], as: UTF8.self) }
        return key + "/" + linkFolder + "/" + chunks.joined(separator: "/")
    }
    static func linkOriginal(_ path: String) -> (key: String, relative: String)? {
        guard let parts = CloudBootFilesRules.parts(path), parts.count >= 3, isKey(parts[0]), parts[1] == linkFolder else { return nil }
        var bytes: [UInt8] = [], buffer = 0, bits = 0
        for character in parts.dropFirst(2).joined().utf8 {
            guard let value = linkAlphabet.firstIndex(of: character) else { return nil }
            buffer = (buffer << 5) | value; bits += 5
            if bits >= 8 { bits -= 8; bytes.append(UInt8((buffer >> bits) & 255)) }
            buffer &= (1 << bits) - 1
        }
        guard let relative = String(bytes: bytes, encoding: .utf8), !relative.hasPrefix(linkFolder + "/"),
            CloudBootFilesRules.cleanRelative(relative), linkPath(key: parts[0], relative: relative) == path else { return nil }
        return (parts[0], relative)
    }
    static func originalPath(_ path: String) -> String {
        linkOriginal(path).map { $0.key + "/" + $0.relative } ?? path
    }

    /// Whether a file of this project folder is one this owner sends, by its path in the folder. Says nothing about checkouts
    /// in it and files git tracks, which never travel: the code copy knows those itself (`CloudCodeBackupPackage.Leaving`).
    public static func carried(in root: URL) -> @Sendable (String) -> Bool {
        let chosen = FileManager.default.contents(atPath: root.appendingPathComponent(listFile).path).flatMap { String(data: $0, encoding: .utf8) }
            .map { Set($0.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }) }
        let start = key(projectId: "") + "/", folders = Folders()
        return { path in
            if let chosen, !chosen.contains(String(path.prefix { $0 != "/" })) { return false }
            return folders.entered(on: path, rule: { refusal(start + $0) == nil }) && refusal(start + path) == nil
        }
    }
    /// The look at the disk (`CloudFolderWalk`) asks the rule for every folder too and never enters one it refuses, such as
    /// `clip.download/`. The same rule is asked here for every folder on the way to a file, once per folder.
    private final class Folders: @unchecked Sendable {
        private let lock = NSLock()
        private var known: [String: Bool] = [:]
        func entered(on path: String, rule: (String) -> Bool) -> Bool {
            guard let cut = path.lastIndex(of: "/") else { return true }
            let folder = String(path[..<cut])
            if let held = lock.withLock({ known[folder] }) { return held }
            let answer = entered(on: folder, rule: rule) && rule(folder)
            lock.withLock { known[folder] = answer }
            return answer
        }
    }

    /// nil when the file at `relative` (`<key>/<folder>/<path>`) travels. Asked on the sending Mac and on arrival.
    public static func refusal(_ relative: String) -> CloudFolderSkip? {
        if let original = linkOriginal(relative) { return refusal(original.key + "/" + original.relative) }
        guard CloudBootFilesRules.cleanRelative(relative), let parts = CloudBootFilesRules.parts(relative), parts.count >= 2,
              parts.count <= CloudFolderFormat.maximumDepth + 2, isKey(parts[0]) else { return .name }
        if parts[1] == linkFolder { return .name }
        if [".claude", ".codex", ".gemini", ".agents", ".mcp.json", "CLAUDE.md", "AGENTS.md", "GEMINI.md"].contains(parts[1]) { return .rebuildable }
        if parts.count > 2, parts[1] == ".terminaldeck", parts[2] == "roots" { return .rebuildable }
        for name in parts.dropFirst().dropLast() where neverFolders.contains(name.lowercased()) { return .rebuildable }
        if parts.last?.lowercased() == ".git" { return .rebuildable }
        if junk(parts[parts.count - 1].lowercased()) { return .temporary }
        return nil
    }
}

/// Where the owner's paths live on this Mac. One folder (the Cloud folder: a path is relative to it), or many (project
/// folders: the first part of a path is a project key, the rest is relative to that project's folder). The many-roots
/// map changes when projects are added or moved; the owner reads it at every step.
public final class CloudFolderRoots: @unchecked Sendable {
    private let lock = NSLock()
    public let single: URL?
    private var many: [String: URL] = [:]
    public init(single: URL) { self.single = single }
    public init(many: [String: URL]) { single = nil; self.many = many }
    public var isMany: Bool { single == nil }
    public func set(_ next: [String: URL]) { lock.withLock { many = next } }
    public var all: [String: URL] { lock.withLock { many } }
    /// The folder and the path inside it. nil: a project not on this Mac (its files wait in the private copy).
    public func locate(_ path: String) -> (root: URL, relative: String)? {
        if let single { return (single, path) }
        guard let slash = path.firstIndex(of: "/") else { return nil }
        guard let root = lock.withLock({ many[String(path[..<slash])] }) else { return nil }
        let rest = CloudProjectFoldersRules.linkOriginal(path)?.relative ?? String(path[path.index(after: slash)...])
        return rest.isEmpty ? nil : (root, rest)
    }
}

extension CloudFolderDisk {
    static func caseClash(_ roots: CloudFolderRoots, _ path: String) -> Bool { roots.locate(path).map { caseClash($0.root, $0.relative) } ?? false }
    static func fileFolderClash(_ roots: CloudFolderRoots, _ path: String) -> Bool { roots.locate(path).map { fileFolderClash($0.root, $0.relative) } ?? false }
    static func stamp(_ roots: CloudFolderRoots, _ path: String) -> Stamp? { roots.locate(path).flatMap { roots.isMany ? BackendCloudProjectNodes.stamp(roots, path: path, root: $0.root, relative: $0.relative) : stamp($0.root, $0.relative) } }
    static func read(_ roots: CloudFolderRoots, _ path: String) -> Read { roots.locate(path).map { roots.isMany ? BackendCloudProjectNodes.read(roots, path: path, root: $0.root, relative: $0.relative) : read($0.root, $0.relative) } ?? .blocked }
    static func modified(_ roots: CloudFolderRoots, _ path: String) -> Int64? { stamp(roots, path)?.modified }
    static func setModified(_ roots: CloudFolderRoots, _ path: String, _ at: Int64) {
        if let place = roots.locate(path) {
            let url = place.root.appendingPathComponent(place.relative)
            if (try? BackendArrivalProjects.Disk.local.node(url).type) == .symlink {
                var times = [timespec(tv_sec: Int(at / 1000), tv_nsec: Int((at % 1000) * 1_000_000)), timespec(tv_sec: Int(at / 1000), tv_nsec: Int((at % 1000) * 1_000_000))]
                _ = utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW)
            } else { setModified(place.root, place.relative, at) }
        }
    }
    static func write(_ roots: CloudFolderRoots, _ path: String, bytes: Data, expecting: String?, cloneFrom: URL? = nil) throws {
        guard let place = roots.locate(path) else { throw CloudFailure.unavailable }
        if roots.isMany { try BackendCloudProjectNodes.write(roots, path: path, root: place.root, relative: place.relative, bytes: bytes, expecting: expecting, cloneFrom: cloneFrom) }
        else { try write(place.root, place.relative, bytes: bytes, expecting: expecting, cloneFrom: cloneFrom) }
    }
    static func remove(_ roots: CloudFolderRoots, _ path: String, expecting: String) throws {
        guard let place = roots.locate(path) else { throw CloudFailure.unavailable }
        if roots.isMany { try BackendCloudProjectNodes.remove(roots, path: path, root: place.root, relative: place.relative, expecting: expecting) }
        else { try remove(place.root, place.relative, expecting: expecting) }
    }
    /// Verify the node actually displaced by an arriving removal. A save can replace the original name
    /// after the owner read it, so that earlier descriptor cannot authorize deleting what is there now.
    static func removeArrived(_ roots: CloudFolderRoots, _ path: String, expecting: String, byteCount: Int,
                              permitted: () -> Bool) throws {
        guard let place = roots.locate(path), let parts = CloudBootFilesRules.parts(place.relative),
              let name = parts.last, let root = BackendCloudBootFilesDisk.openRoot(place.root) else { throw CloudFailure.unavailable }
        defer { close(root) }
        guard let parent = try BackendCloudBootFilesDisk.descend(root, Array(parts.dropLast()), create: false) else {
            throw CloudFailure.versionChanged
        }
        defer { close(parent) }
        guard BackendCloudBootFilesDisk.lookup(parent, name) == .exact, permitted() else { throw CloudFailure.versionChanged }
        let stage = ".td-cloud-removal-" + UUID().uuidString.lowercased()
        guard renameatx_np(parent, name, parent, stage, UInt32(RENAME_EXCL)) == 0 else { throw CloudFailure.versionChanged }
        var removed = false
        defer {
            if !removed, renameatx_np(parent, stage, parent, name, UInt32(RENAME_EXCL)) != 0 {
                CloudSyncDiagnostics.shared.info("An arriving removal kept a displaced file beside the original as " + stage)
            }
            fsync(parent)
        }

        var before = stat(), after = stat()
        guard fstatat(parent, stage, &before, AT_SYMLINK_NOFOLLOW) == 0 else { throw CloudFailure.versionChanged }
        let verified: Data
        if roots.isMany, CloudProjectFoldersRules.linkOriginal(path) != nil {
            guard before.st_mode & S_IFMT == S_IFLNK else { throw CloudFailure.versionChanged }
            let stagedRelative = (parts.dropLast() + [stage]).joined(separator: "/")
            verified = try BackendCloudProjectNodes.original(roots, root: place.root, relative: stagedRelative)
        } else {
            guard before.st_mode & S_IFMT == S_IFREG, before.st_size == byteCount else { throw CloudFailure.versionChanged }
            let descriptor = openat(parent, stage, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw CloudFailure.versionChanged }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var opened = stat()
            guard fstat(descriptor, &opened) == 0,
                  BackendCloudBootFilesLooks.Stamp(opened) == BackendCloudBootFilesLooks.Stamp(before),
                  opened.st_mode & S_IFMT == S_IFREG else { throw CloudFailure.versionChanged }
            verified = try handle.read(upToCount: byteCount + 1) ?? Data()
            guard verified.count == byteCount else { throw CloudFailure.versionChanged }
        }
        guard BackendCloudBrainMemoryHash.bytes(verified) == expecting, permitted(),
              fstatat(parent, stage, &after, AT_SYMLINK_NOFOLLOW) == 0,
              BackendCloudBootFilesLooks.Stamp(before) == BackendCloudBootFilesLooks.Stamp(after) else {
            throw CloudFailure.versionChanged
        }
        guard unlinkat(parent, stage, 0) == 0 else { throw CloudFailure.unavailable }
        removed = true
        var folder = place.root.appendingPathComponent(place.relative).deletingLastPathComponent()
        let top = place.root.standardizedFileURL.path
        while folder.standardizedFileURL.path.hasPrefix(top + "/"), rmdir(folder.path) == 0 {
            folder = folder.deletingLastPathComponent()
        }
    }

    /// The file's own place on disk (for an APFS clone into the private copy). nil for a project not on this Mac.
    static func url(_ roots: CloudFolderRoots, _ path: String) -> URL? { roots.locate(path).map { $0.root.appendingPathComponent($0.relative) } }
}

extension CloudFolderWalk {
    /// One look over every root. One folder: as before. Many: each project's travelling folders, paths under its key.
    static func run(_ roots: CloudFolderRoots, kind: CloudFileKind, travelling: [String: Entry] = [:]) -> CloudFolderWalk {
        if let single = roots.single { return run(single, kind: kind, travelling: travelling) }
        var walk = CloudFolderWalk()
        for (key, root) in roots.all.sorted(by: { $0.key < $1.key }) {
            guard CloudProjectFoldersRules.realFolder(root) else { continue }
            // The project folder is a code checkout itself: what git tracks never travels.
            var tracked: Set<String>?
            if CloudProjectFoldersRules.isCheckout(root) {
                guard let files = CloudProjectFoldersRules.trackedFiles(projectRoot: root) else { walk.reliable = false; walk.notWalked.insert(key); continue }
                tracked = files
            }
            let part = run(root, kind: kind, prefix: key + "/", tracked: tracked, projectRoots: roots, travelling: travelling)
            walk.merge(part)
            if !part.present || (!part.reliable && part.files.isEmpty) { walk.notWalked.insert(key) }
            if walk.files.count > kind.maximumFiles { walk.reliable = false; walk.notWalked = Set(roots.all.keys); return walk }
        }
        return walk
    }
    mutating func merge(_ other: CloudFolderWalk) {
        files.merge(other.files) { first, _ in first }
        for (why, count) in other.skipped { skipped[why, default: 0] += count }
        secretNames += other.secretNames; spellingNames += other.spellingNames
        excludedPaths.formUnion(other.excludedPaths)
        bytes += other.bytes
        if !other.present || !other.reliable { reliable = false }
    }
}
