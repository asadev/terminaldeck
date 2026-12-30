import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

public enum BackendFileUploadOutcome: Sendable {
    /// Parts 1 to the last one named so far (or the highest one received) that are not here yet.
    case waiting(received: Int, missing: [Int])
    case saved(path: String, size: Int)
}

/// The `part`, `last` and `sha256` of one files.upload call.
struct BackendDeckToolsFilesPart: Sendable {
    let number: Int, last: Bool, sha256: String

    /// nil: the whole file is in this one call. A checksum given with it is still checked.
    static func named(_ args: NativeRPCValue, bytes: Data) throws -> Self? {
        typealias A = BackendDeckToolsArgs
        let checksum = try A.optStr(args, "sha256")?.lowercased()
        if let checksum, checksum.range(of: "^[0-9a-f]{64}$", options: .regularExpression) == nil { throw A.bad("sha256 must be the 64 hex characters of the whole file's checksum") }
        let last = try A.optBool(args, "last", false)
        guard !args["part"].isNullish else {
            if last { throw A.bad("last needs part: the number of this part, from 1") }
            if let checksum, checksum != BackendFileUploadParts.checksum(bytes) { throw A.bad("the checksum does not fit the file that arrived, so nothing was saved. Send it again.") }
            return nil
        }
        guard let checksum else { throw A.bad("sha256 is required with part: the checksum of the whole file, the same on every part") }
        return .init(number: try A.int(args, "part", 1, BackendFileUploadParts.mostParts), last: last, sha256: checksum)
    }
    func waiting(received: Int, missing: [Int]) -> NativeRPCValue {
        let shown = missing.prefix(50)
        return BackendDeckToolsSupport.object([("part", .number(Double(number))), ("received", .number(Double(received))), ("complete", .bool(false)),
            ("missing", .array(shown.map { .number(Double($0)) })),
            ("note", .string(missing.isEmpty ? "This part is here. The file appears once the part with last: true has arrived."
                : "This part is here. Still missing: \(shown.map(String.init).joined(separator: ", "))\(missing.count > shown.count ? " and \(missing.count - shown.count) more" : "")."))])
    }
}

/// Files that arrive in parts. The parts lie in the system's temporary folder, one folder per running app, and only a
/// complete file with the right checksum leaves it. What an earlier run left there goes when the app starts next.
actor BackendFileUploadParts {
    enum Added: Sendable { case waiting(received: Int, missing: [Int]), whole(Data), already(path: String, size: Int) }
    static let mostParts = 20_000, mostBytes = 128 * 1024 * 1024
    static let place = FileManager.default.temporaryDirectory.appendingPathComponent("terminal-deck-upload-parts", isDirectory: true)
    static let shared = BackendFileUploadParts(root: place)

    private struct Key: Hashable { let name: String, sha256: String }
    private struct Open { let folder: URL; var sizes: [Int: Int] = [:]; var last: Int? }
    private let own: URL
    private var open: [Key: Open] = [:]
    /// So that a last part sent twice, because its answer was lost, gives the same path instead of a new upload.
    private var done: [Key: (path: String, size: Int)] = [:]

    init(root: URL) { own = root.appendingPathComponent("\(getpid())-" + UUID().uuidString, isDirectory: true) }

    func add(name: String, sha256: String, part: Int, last: Bool, bytes: Data) throws -> Added {
        let key = Key(name: name, sha256: sha256)
        if let saved = done[key] {
            if part > 1, open[key] == nil, FileManager.default.fileExists(atPath: saved.path) { return .already(path: saved.path, size: saved.size) }
            done[key] = nil
        }
        var upload = open[key] ?? Open(folder: own.appendingPathComponent(UUID().uuidString, isDirectory: true))
        if let end = upload.last, last ? end != part : part > end {
            throw BackendDeckToolsArgs.bad("part \(end) was already named as the last one of this file")
        }
        if last, let highest = upload.sizes.keys.max(), highest > part { throw BackendDeckToolsArgs.bad("part \(highest) of this file is already here, so part \(part) cannot be the last one") }
        guard upload.sizes.filter({ $0.key != part }).values.reduce(bytes.count, +) <= Self.mostBytes else {
            forget(key, upload); throw BackendDeckToolsArgs.bad("at most \(Self.mostBytes / 1024 / 1024) MB can be sent this way. The parts that were here are gone.")
        }
        try FileManager.default.createDirectory(at: upload.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try bytes.write(to: upload.folder.appendingPathComponent(String(part)), options: .atomic)
        upload.sizes[part] = bytes.count
        if last { upload.last = part }
        open[key] = upload
        let missing = (1...(upload.last ?? upload.sizes.keys.max() ?? part)).filter { upload.sizes[$0] == nil }
        guard let end = upload.last, missing.isEmpty else { return .waiting(received: upload.sizes.count, missing: missing) }
        defer { forget(key, upload) }
        var whole = Data()
        for number in 1...end { whole.append(try Data(contentsOf: upload.folder.appendingPathComponent(String(number)))) }
        guard Self.checksum(whole) == sha256 else {
            throw BackendDeckToolsArgs.bad("all \(end) parts are here, but together their checksum is not the sha256 you gave, so nothing was saved. Send the file again from part 1.")
        }
        return .whole(whole)
    }
    func saved(name: String, sha256: String, path: String, size: Int) {
        if done.count >= 200 { done.removeAll() }
        done[Key(name: name, sha256: sha256)] = (path, size)
    }
    private func forget(_ key: Key, _ upload: Open) {
        open[key] = nil
        try? FileManager.default.removeItem(at: upload.folder)
    }

    static func checksum(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    /// Removes what apps that no longer run left behind; the folder of a running one (another copy of the app) stays.
    static func clearLeftovers(in root: URL = place) {
        for folder in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard let id = folder.lastPathComponent.split(separator: "-").first.flatMap({ pid_t($0) }), id > 0 else { continue }
            if id == getpid() || kill(id, 0) == 0 || errno == EPERM { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }
}
