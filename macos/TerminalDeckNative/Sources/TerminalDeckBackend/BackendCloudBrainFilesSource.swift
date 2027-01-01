import Foundation
import Darwin
import TerminalDeckNativeCore

/// What arrived from another device, after its whole-resource hash was checked.
public struct BackendCloudBrainFilesIncoming: Sendable {
    public let sourceId: String
    public let relative: String
    public let bytes: Data
    public let projectId: String?
    public let rootId: String?
    public let originDevice: String
}

/// Where an owner wants a verified incoming file. The engine performs the write itself: create-only, read back,
/// never over different bytes (those are kept beside it as a conflict).
public enum BackendCloudBrainFilesPlacement: Sendable {
    case write(URL, Data)
    /// Machine-bound or inert-by-design history: kept readable in the Cloud archive area, never projected live.
    case archiveOnly(String)
    /// Destination not known on this Mac yet (for example a project folder that has no path here). Retried later.
    case waiting(String)
}

public enum BackendCloudBrainFilesProjection: Sendable {
    /// The same relative path under this device's root, optionally with runtime-only fields neutralised.
    case createOnly(transform: (@Sendable (String, Data) throws -> Data)?)
    case archiveOnly(String)
    case custom(@Sendable (BackendCloudBrainFilesIncoming) async throws -> BackendCloudBrainFilesPlacement)
}

/// One owner folder of a file-shaped brain row. Everything is explicit: no home scanning, no guessed roots.
public struct BackendCloudBrainFilesSource: Sendable {
    public let sourceId: String
    public let root: URL
    /// Relative glob patterns (`*` within one name, `**` across folders). Anything else under the root is not this row's data.
    public let include: [String]
    /// Runtime-only items excluded by design (locks, sockets, helper executables). They are not counted as missing.
    public let exclude: [String]
    /// Hand removals of these paths are lasting device-only absences.
    public let localOnlyRemovals: [String]
    /// fix9 C49: paths whose arrived pieces are dropped once the file is placed, also in an engine that is not lean
    /// (pictures: the placed file and its retained copy are enough).
    public let leanParts: [String]
    public let excludeExecutables: Bool
    /// Text-only rows report binary files as blocked with this reason instead of uploading them.
    public let binaryBlockedReason: String?
    /// Absent root: true when the folder simply was never created (the parent exists); false when it must exist.
    public let optional: Bool
    public let projection: BackendCloudBrainFilesProjection
    /// Project identity for a relative path, attached to its operations so another Mac can place it by its own path map.
    public let project: (@Sendable (String) -> (projectId: String, rootId: String)?)?
    /// The one rule (14 Nov): when set, a new version's stamp is this time (ms) for the path, never later than now and
    /// never earlier than its parent's stamp, instead of the moment it was recorded. Boot files give the modification
    /// time of the person's own file. nil = the moment it was recorded (every other row, unchanged).
    public let modifiedAt: (@Sendable (String) -> Int64?)?
    /// `include` and `exclude` taken apart once: a walk asks them for every file it meets.
    private let includes: [BackendCloudBrainFilesPattern]
    private let excludes: [BackendCloudBrainFilesPattern]
    public init(sourceId: String, root: URL, include: [String], exclude: [String] = [], localOnlyRemovals: [String] = [], leanParts: [String] = [], excludeExecutables: Bool = false,
                binaryBlockedReason: String? = nil, optional: Bool = true, projection: BackendCloudBrainFilesProjection,
                project: (@Sendable (String) -> (projectId: String, rootId: String)?)? = nil,
                modifiedAt: (@Sendable (String) -> Int64?)? = nil) {
        self.sourceId = sourceId; self.root = root; self.include = include; self.exclude = exclude
        self.localOnlyRemovals = localOnlyRemovals; self.leanParts = leanParts
        self.excludeExecutables = excludeExecutables; self.binaryBlockedReason = binaryBlockedReason; self.optional = optional
        self.projection = projection; self.project = project; self.modifiedAt = modifiedAt
        includes = include.map(BackendCloudBrainFilesPattern.init); excludes = exclude.map(BackendCloudBrainFilesPattern.init)
    }
    static func validSourceId(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= 96, !id.hasPrefix("-"), !id.hasSuffix("/"), !id.contains("//") else { return false }
        return id.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 47 }
    }
    func included(_ relative: String) -> Bool {
        let path = BackendCloudBrainFilesPattern.Path(relative)
        return includes.contains { $0.matches(path) } && !excludes.contains { $0.matches(path) }
    }
    func mayContain(directory relative: String) -> Bool {
        let path = BackendCloudBrainFilesPattern.Path(relative)
        return !excludes.contains { $0.matches(path) } && includes.contains { $0.couldContain(directory: path) }
    }
    /// A key's path must be one this source may hold; a cloud record cannot place an arbitrary file (for example an auth file).
    static func safeRelative(_ relative: String) -> Bool {
        guard !relative.isEmpty, relative.utf8.count <= 1024, !relative.hasPrefix("/"), !relative.contains("\0"), !relative.contains("\\") else { return false }
        return relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }
}

enum BackendCloudBrainFilesGlob {
    static func matches(_ pattern: String, _ path: String) -> Bool {
        BackendCloudBrainFilesPattern(pattern).matches(.init(path))
    }
    /// True when something below `directory` could match the pattern; lets a walk skip unrelated trees (for example transcripts).
    static func couldContain(_ pattern: String, directory: String) -> Bool {
        BackendCloudBrainFilesPattern(pattern).couldContain(directory: .init(directory))
    }
}

/// One name pattern (`fnmatch`, no flags), taken apart once. Almost every pattern is a plain name or has one `*`; those are
/// compared as bytes, with `fnmatch`'s answer. Any other pattern goes to `fnmatch` itself.
struct BackendCloudBrainFilesName: Sendable {
    private enum Form: Sendable { case exact([UInt8]), around([UInt8], [UInt8]), other(String) }
    private let form: Form
    init(_ pattern: String) {
        let bytes = Array(pattern.utf8), star = UInt8(ascii: "*")
        if bytes.contains(where: { [UInt8(ascii: "?"), UInt8(ascii: "["), UInt8(ascii: "\\")].contains($0) }) { form = .other(pattern) }
        else if let at = bytes.firstIndex(of: star) {
            form = bytes[(at + 1)...].contains(star) ? .other(pattern) : .around(Array(bytes[..<at]), Array(bytes[(at + 1)...]))
        } else { form = .exact(bytes) }
    }
    func matches(_ name: ArraySlice<UInt8>) -> Bool {
        switch form {
        case .exact(let bytes): return name.count == bytes.count && name.elementsEqual(bytes)
        case .around(let head, let tail):
            return name.count >= head.count + tail.count && name.suffix(tail.count).elementsEqual(tail) && name.prefix(head.count).elementsEqual(head)
        case .other(let pattern): return fnmatch(pattern, String(decoding: name, as: UTF8.self), 0) == 0
        }
    }
}

/// One path pattern (`*` within one name, `**` across folders), taken apart once.
/// Idle load (31 Dec): the 10-minute look split every pattern and every path again at each comparison, every pattern for
/// every file of the AI folders, in two kinds; that was about a quarter of the look.
struct BackendCloudBrainFilesPattern: Sendable {
    struct Path {
        let names: [ArraySlice<UInt8>]
        init(_ path: String) { names = Array(path.utf8).split(separator: UInt8(ascii: "/")) }
    }
    private enum Part: Sendable { case across, name(BackendCloudBrainFilesName) }
    private let parts: [Part]
    init(_ pattern: String) {
        parts = pattern.split(separator: "/").map { $0 == "**" ? .across : .name(.init(String($0))) }
    }
    func matches(_ path: Path) -> Bool { match(0, path.names, 0) }
    func couldContain(directory: Path) -> Bool {
        for (n, name) in directory.names.enumerated() {
            guard n < parts.count else { return false }
            switch parts[n] {
            case .across: return true
            case .name(let pattern): guard pattern.matches(name) else { return false }
            }
        }
        return parts.count > directory.names.count
    }
    private func match(_ part: Int, _ names: [ArraySlice<UInt8>], _ at: Int) -> Bool {
        var part = part, at = at
        while part < parts.count {
            switch parts[part] {
            case .across:
                if part == parts.count - 1 { return true }
                return (at...names.count).contains { match(part + 1, names, $0) }
            case .name(let pattern):
                guard at < names.count, pattern.matches(names[at]) else { return false }
                part += 1; at += 1
            }
        }
        return at == names.count
    }
}

/// A complete, uncapped enumeration of one source root. Unreadable or linked items are counted, never silently skipped.
struct BackendCloudBrainFilesWalk: Sendable {
    var files: [String] = []
    var bytes: Int64 = 0
    var blocked: [String] = []
    /// False when the root (or something under it) could not be enumerated: removals must not be inferred then.
    var reliable = true

    private final class Problems: @unchecked Sendable { var unreadable = 0 }

    static func run(_ source: BackendCloudBrainFilesSource) -> BackendCloudBrainFilesWalk {
        var walk = BackendCloudBrainFilesWalk()
        let fm = FileManager.default, root = source.root
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory) else {
            var parentIsDirectory: ObjCBool = false
            let parent = root.deletingLastPathComponent()
            if source.optional, fm.fileExists(atPath: parent.path, isDirectory: &parentIsDirectory), parentIsDirectory.boolValue { return walk }
            walk.blocked = ["This folder is not reachable on this Mac."]; walk.reliable = false; return walk
        }
        guard isDirectory.boolValue else { walk.blocked = ["This source is not a folder."]; walk.reliable = false; return walk }
        let problems = Problems()
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [], errorHandler: { _, _ in
            problems.unreadable += 1; return true
        }) else { walk.blocked = ["This folder could not be read."]; walk.reliable = false; return walk }
        let base = ArrivalNativeSystemPath.path(root.path), under = base + "/", wanted = Set(keys)
        let resolvedRoot = ArrivalNativeSystemPath.path(root.resolvingSymlinksInPath().path)
        var links = 0, binary = 0
        for case let url as URL in e {
            let local = ArrivalNativeSystemPath.path(url.path)
            guard local.hasPrefix(under) else { problems.unreadable += 1; continue }
            let relative = String(local.dropFirst(under.count))
            guard let info = try? url.resourceValues(forKeys: wanted) else { problems.unreadable += 1; continue }
            if info.isSymbolicLink == true {
                // The enumerator never descends a link. A link back inside this root is an alias of content that is walked anyway.
                if source.included(relative) || source.mayContain(directory: relative) {
                    let target = ArrivalNativeSystemPath.path(url.resolvingSymlinksInPath().path)
                    if !target.hasPrefix(resolvedRoot + "/") { links += 1 }
                }
                continue
            }
            if info.isDirectory == true {
                if !source.mayContain(directory: relative) { e.skipDescendants() }
                continue
            }
            guard info.isRegularFile == true, source.included(relative) else { continue }
            if source.excludeExecutables, fm.isExecutableFile(atPath: url.path) { continue }
            if source.binaryBlockedReason != nil, !isText(url) { binary += 1; continue }
            walk.files.append(relative)
            walk.bytes += Int64(info.fileSize ?? 0)
        }
        walk.finish(links: links, unreadable: problems.unreadable, binary: binary, source: source)
        return walk
    }
    mutating func finish(links: Int, unreadable: Int, binary: Int, source: BackendCloudBrainFilesSource) {
        files.sort()
        if links > 0 { blocked.append("\(links) linked item\(links == 1 ? " is" : "s are") not followed.") }
        if unreadable > 0 { blocked.append("\(unreadable) item\(unreadable == 1 ? "" : "s") could not be read."); reliable = false }
        if binary > 0, let reason = source.binaryBlockedReason { blocked.append("\(binary) non-text file\(binary == 1 ? "" : "s"): " + reason) }
    }
    /// Which of `paths` a whole walk would find, without the walk: each folder on the way is listed once, so a name counts
    /// only as it is spelled on disk, and a link is never followed. `reliable` speaks of these paths only.
    static func run(_ source: BackendCloudBrainFilesSource, only paths: [String]) -> BackendCloudBrainFilesWalk {
        let fm = FileManager.default, root = source.root
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else { return run(source) }
        var walk = BackendCloudBrainFilesWalk(), listings: [String: [String: String]] = [:], unreadable = 0
        /// Names in a folder; empty when it is gone, nil when it cannot be read.
        func names(_ folder: String) -> [String: String]? {
            if let held = listings[folder] { return held }
            let path = folder.isEmpty ? root.path : root.path + "/" + folder
            var info = stat()
            var found: [String: String] = [:]
            do { for name in try fm.contentsOfDirectory(atPath: path) { found[name] = name } }
            catch { guard lstat(path, &info) != 0, errno == ENOENT else { return nil } }
            listings[folder] = found
            return found
        }
        paths: for path in Set(paths) where BackendCloudBrainFilesSource.safeRelative(path) {
            let parts = path.split(separator: "/").map(String.init)
            var at = ""
            for (n, part) in parts.enumerated() {
                guard let listed = names(at) else { unreadable += 1; continue paths }
                guard let name = listed[part] else { continue paths }
                at = at.isEmpty ? name : at + "/" + name
                let url = root.appendingPathComponent(at)
                var info = stat()
                guard lstat(url.path, &info) == 0 else { if errno != ENOENT { unreadable += 1 }; continue paths }
                if n < parts.count - 1 {
                    guard info.st_mode & S_IFMT == S_IFDIR, source.mayContain(directory: at) else { continue paths }
                    continue
                }
                guard info.st_mode & S_IFMT == S_IFREG, source.included(at) else { continue paths }
                if source.excludeExecutables, fm.isExecutableFile(atPath: url.path) { continue paths }
                if source.binaryBlockedReason != nil, !isText(url) { continue paths }
                walk.files.append(at)
                walk.bytes += Int64(info.st_size)
            }
        }
        walk.files.sort()
        if unreadable > 0 { walk.blocked.append("\(unreadable) item\(unreadable == 1 ? "" : "s") could not be read."); walk.reliable = false }
        return walk
    }
    static func isText(_ url: URL) -> Bool {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size <= 8 * 1024 * 1024,
              let data = try? Data(contentsOf: url) else { return false }
        return !data.contains(0) && String(data: data, encoding: .utf8) != nil
    }
}

/// One registered project folder on this Mac, from the project registry and the device path map (§5.3).
public struct BackendCloudBrainProjectRoot: Sendable, Equatable {
    public let projectId: String
    public let rootId: String
    public let path: URL
    public init(projectId: String, rootId: String, path: URL) { self.projectId = projectId; self.rootId = rootId; self.path = path }
}

/// Neutral helpers shared by the file-row factories.
enum BackendCloudBrainFilesNames {
    static let locks = ["**/*.lock", "**/*.pid", "**/*.sock", "**/*.socket", "**/.DS_Store", "**/.td-cloud-*"]
    /// Reversible, source-id-safe token (lowercase hex of the UTF-8 bytes); long values use a stable hash.
    static func token(_ value: String) -> String {
        let bytes = value.utf8, digits = Array("0123456789abcdef".utf8)
        guard bytes.count <= 40 else { return "h" + String(BackendCloudBrainMemoryHash.bytes(Data(bytes)).prefix(40)) }
        return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }
    static func untoken(_ token: String) -> String? {
        guard !token.hasPrefix("h"), token.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = token.startIndex
        while index < token.endIndex {
            let next = token.index(index, offsetBy: 2)
            guard let byte = UInt8(token[index..<next], radix: 16) else { return nil }
            bytes.append(byte); index = next
        }
        return String(bytes: bytes, encoding: .utf8)
    }
}
