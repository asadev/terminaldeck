import Darwin
import Foundation
import TerminalDeckNativeCore

/// 13 Dec (MacBook): a Cloud kind's own state folder whose database is damaged is set aside beside itself, never
/// deleted (`boot-files` → `boot-files.damaged-20261214-101500`), so that kind can start fresh. Only the app's own
/// state folder moves: never a link, and never when a folder of his (a place or root of that kind) is that folder or
/// lies inside it.
enum BackendCloudStateAside {
    /// Once per state folder per app run: a folder that is damaged again at once (a failing disk) is not set aside at
    /// every setup retry, which would fill the disk with copies; the kind then stays stopped with the file named.
    private static let lock = NSLock()
    nonisolated(unsafe) private static var doneThisRun: Set<String> = []

    enum Boundary: Equatable {
        case ordinary
        case before(Int64)
        case unreadable
    }

    private static let boundaryName = ".recovery-boundary-ms"

    static func wasSetAside(_ stateRoot: URL) -> Bool { boundary(stateRoot) != .ordinary }

    /// Persisted milliseconds survive a restart without having to list the parent directory. A legacy name
    /// establishes only a second, so every pack committed in that second counts as potentially older.
    static func boundary(_ stateRoot: URL) -> Boundary {
        let state = stateRoot.standardizedFileURL
        let marker = state.appendingPathComponent(boundaryName)
        var info = stat()
        if lstat(marker.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, (1...20).contains(info.st_size),
                  let text = try? String(contentsOf: marker, encoding: .utf8),
                  let at = Int64(text), at > 0, at < Int64.max else { return .unreadable }
            // Ordering inside one millisecond is unknown too.
            return .before(at + 1)
        }
        guard errno == ENOENT else { return .unreadable }

        let prefix = state.lastPathComponent + ".damaged-"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: state.deletingLastPathComponent().path) else {
            return .unreadable
        }
        var latest: Int64?
        for name in names where name.hasPrefix(prefix) {
            let text = String(name.dropFirst(prefix.count).prefix(15))
            guard let date = stamp.date(from: text), stamp.string(from: date) == text else { return .unreadable }
            let end = Int64(date.timeIntervalSince1970) * 1000 + 1000
            latest = max(latest ?? end, end)
        }
        return latest.map { .before($0) } ?? .ordinary
    }
    nonisolated(unsafe) private static let stamp: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMdd-HHmmss"
        return format
    }()

    static func setAside(_ stateRoot: URL, keeping protected: [URL], now: Date = Date()) throws -> URL {
        let fm = FileManager.default
        let state = stateRoot.standardizedFileURL
        guard lock.withLock({ doneThisRun.insert(state.path).inserted }) else { throw CloudFailure.unavailable }
        var info = stat()
        guard lstat(state.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw CloudFailure.unsafeConfiguration }
        for root in protected {
            let mine = root.standardizedFileURL.path
            guard mine != state.path, !mine.hasPrefix(state.path + "/") else { throw CloudFailure.unsafeConfiguration }
        }
        let name = state.lastPathComponent + ".damaged-" + stamp.string(from: now)
        let parent = state.deletingLastPathComponent()
        var aside = parent.appendingPathComponent(name, isDirectory: true)
        var number = 2
        while fm.fileExists(atPath: aside.path) {
            aside = parent.appendingPathComponent(name + "-\(number)", isDirectory: true); number += 1
        }
        try fm.moveItem(at: state, to: aside)
        try fm.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let milliseconds = Int64((now.timeIntervalSince1970 * 1000).rounded())
        try Data(String(milliseconds).utf8).write(to: state.appendingPathComponent(boundaryName), options: .atomic)
        return aside
    }
}
