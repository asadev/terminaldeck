import Darwin
import Foundation
import TerminalDeckNativeCore

enum CloudOwnDisk {
    /// A folder's times and its file events are trusted only on the disk the app's own data is on. An outside disk may be
    /// changed by another computer while it is unplugged, a network disk at any time, and some formats (exFAT) do not move a
    /// folder's time when a name in it comes or goes.
    static func holds(_ info: stat) -> Bool {
        var home = stat()
        return stat(NSHomeDirectory(), &home) == 0 && home.st_dev == info.st_dev
    }
    static func holds(_ folder: URL) -> Bool {
        var info = stat()
        return stat(folder.path, &info) == 0 && holds(info)
    }
}

/// 1 Jan 2027 (his Mac, 0.23.10: every ten minutes 17 seconds of work at up to two cores, with nothing changed): the looks for
/// AI settings and for private instruction files each walked every project folder from the start, name by name. What a walk
/// decided about the names of a folder is kept here for the next one. macOS moves a folder's own times whenever a name in
/// it is added, removed or renamed, so a folder with the same times holds the same names, and one question per folder is
/// enough. What is IN a file, its size and its rights are never kept: the callers ask each file they get, as before.
/// Not kept: a folder that changed in the two seconds before it was read (its times could not tell a second change), one
/// that is not on the app's own disk, and anything older than an hour (then everything is read again).
final class BackendCloudBrainFilesMemory: @unchecked Sendable {
    static let shared = BackendCloudBrainFilesMemory()
    struct Stamp: Equatable, Sendable {
        let device: dev_t, node: UInt64, changed: Int, changedNano: Int, moved: Int, movedNano: Int
        init(_ info: stat) {
            device = info.st_dev; node = info.st_ino
            changed = info.st_mtimespec.tv_sec; changedNano = info.st_mtimespec.tv_nsec
            moved = info.st_ctimespec.tv_sec; movedNano = info.st_ctimespec.tv_nsec
        }
    }
    /// The names of one folder that count for this walk; everything else in it does not.
    struct Folder: Sendable { let stamp: Stamp; var files: [String] = [], folders: [String] = [], links: [String] = [] }
    private struct Tree { let wholeAt: Date, folders: [String: Folder] }
    static let longest: TimeInterval = 3_600
    static let settled = 2
    private let lock = NSLock()
    private var trees: [String: Tree] = [:]
    /// Tests: folders whose names were read and judged in the last walk.
    private(set) var readLast = 0

    private static func key(_ source: BackendCloudBrainFilesSource, _ base: String) -> String {
        ([base] + source.include + ["\u{1}"] + source.exclude).joined(separator: "\u{0}")
    }

    /// The answer of `BackendCloudBrainFilesWalk.run(source)`, from what the last walk knows wherever that still holds.
    /// `namesOnly`: for an owner that asks every file it gets by itself (53,000 on his Mac, each was asked twice): the names a
    /// folder holds are known from the folder, so no file is asked here, and `bytes` stays 0.
    func run(_ source: BackendCloudBrainFilesSource, now: Date = Date(), namesOnly: Bool = false) -> BackendCloudBrainFilesWalk {
        let base = ArrivalNativeSystemPath.path(source.root.path)
        var top = stat()
        guard lstat(base, &top) == 0, top.st_mode & S_IFMT == S_IFDIR, CloudOwnDisk.holds(top) else {
            return BackendCloudBrainFilesWalk.run(source)
        }
        let key = Self.key(source, base)
        let last = lock.withLock { trees[key] }.flatMap { now >= $0.wholeAt && now.timeIntervalSince($0.wholeAt) < Self.longest ? $0 : nil }
        let started = Int(Date().timeIntervalSince1970)
        var next: [String: Folder] = [:], read = 0, unreadable = 0, links = 0, binary = 0
        var walk = BackendCloudBrainFilesWalk()
        let resolvedRoot = ArrivalNativeSystemPath.path(source.root.resolvingSymlinksInPath().path)
        var open = [""]
        while let here = open.popLast() {
            let path = here.isEmpty ? base : base + "/" + here, below = here.isEmpty ? "" : here + "/"
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { unreadable += 1; continue }
            let stamp = Stamp(info)
            let folder: Folder
            if let held = last?.folders[here], held.stamp == stamp { folder = held; next[here] = held }
            else {
                read += 1
                guard let found = Self.read(path, below: below, stamp: stamp, source: source) else { unreadable += 1; continue }
                folder = found
                var after = stat()
                if lstat(path, &after) == 0, Stamp(after) == stamp, stamp.device == top.st_dev,
                   max(stamp.changed, stamp.moved) < started - Self.settled { next[here] = found }
            }
            for name in folder.folders { open.append(below + name) }
            for name in folder.links {
                let target = ArrivalNativeSystemPath.path(source.root.appendingPathComponent(below + name).resolvingSymlinksInPath().path)
                if !target.hasPrefix(resolvedRoot + "/") { links += 1 }
            }
            if namesOnly, !source.excludeExecutables, source.binaryBlockedReason == nil {
                walk.files += folder.files.map { below + $0 }
                continue
            }
            for name in folder.files {
                let relative = below + name, url = source.root.appendingPathComponent(relative)
                guard lstat(base + "/" + relative, &info) == 0 else { unreadable += 1; continue }
                guard info.st_mode & S_IFMT == S_IFREG else { continue }
                if source.excludeExecutables, FileManager.default.isExecutableFile(atPath: url.path) { continue }
                if source.binaryBlockedReason != nil, !BackendCloudBrainFilesWalk.isText(url) { binary += 1; continue }
                walk.files.append(relative); walk.bytes += Int64(info.st_size)
            }
        }
        lock.withLock { trees[key] = Tree(wholeAt: last?.wholeAt ?? now, folders: next); readLast = read }
        walk.finish(links: links, unreadable: unreadable, binary: binary, source: source)
        return walk
    }
    /// The folder's names, judged by the source's rules. nil: it could not be read.
    private static func read(_ path: String, below: String, stamp: Stamp, source: BackendCloudBrainFilesSource) -> Folder? {
        guard let stream = opendir(path) else { return nil }
        defer { closedir(stream) }
        var folder = Folder(stamp: stamp)
        while true {
            errno = 0
            guard let entry = readdir(stream) else { return errno == 0 ? folder : nil }
            let read = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(validatingCString: $0) }
            }
            guard let name = read else { return nil }
            if name == "." || name == ".." { continue }
            var kind = Int32(entry.pointee.d_type)
            if kind == DT_UNKNOWN {
                var info = stat()
                guard lstat(path + "/" + name, &info) == 0 else { return nil }
                switch info.st_mode & S_IFMT { case S_IFDIR: kind = DT_DIR; case S_IFREG: kind = DT_REG; case S_IFLNK: kind = DT_LNK; default: break }
            }
            let relative = below + name
            switch kind {
            case DT_LNK: if source.included(relative) || source.mayContain(directory: relative) { folder.links.append(name) }
            case DT_DIR: if source.mayContain(directory: relative) { folder.folders.append(name) }
            case DT_REG: if source.included(relative) { folder.files.append(name) }
            default: break
            }
        }
    }
}
