import Foundation
import Darwin
import CryptoKit
import TerminalDeckNativeCore

/// Descriptor based download writes. WebKit receives only a private staging
/// URL; a finished file is published with macOS's exclusive rename semantics.
/// No constructor opens a folder, and no downloaded bytes are transformed.
enum BackendBrowserDownloadsStorage {
    static func validPath(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              !path.split(separator: "/").contains("..") else {
            throw NativeRPCError.invalidArguments("A download folder must be an absolute path without control characters or parent traversal.")
        }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    /// Each component is opened relative to the previous descriptor. A symlink
    /// anywhere in a selected path is refused instead of silently leaving it. Only the home folder (and the app's data
    /// folder) may itself lie behind a link: its real place is written in first, nothing below it may be one.
    static func directory(_ url: URL, create: Bool, home: String = NSHomeDirectory()) throws -> Int32 {
        _ = try validPath(url.path)
        var held = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard held >= 0 else { throw failure("The download root could not be opened") }
        do {
            for part in ArrivalNativeSystemPath.path(ArrivalNativeSystemPath.behindOwnFolder(url.path, home: home)).split(separator: "/").map(String.init) {
                var next = openat(held, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0, errno == ENOENT, create {
                    guard mkdirat(held, part, 0o700) == 0 || errno == EEXIST else { throw failure("The download folder could not be made") }
                    next = openat(held, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else { throw failure("The download folder is unavailable or contains a symbolic link") }
                Darwin.close(held); held = next
            }
            return held
        } catch { Darwin.close(held); throw error }
    }

    static func exists(_ name: String, in fd: Int32) -> Bool {
        var info = stat()
        return fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT
    }

    static func candidate(_ suggested: String, in fd: Int32, taken: Set<String>) throws -> String {
        let clean = BrowserDownloadNaming.name(suggested)
        let path = URL(fileURLWithPath: clean)
        let ext = path.pathExtension
        let stem = ext.isEmpty ? clean : String(clean.dropLast(ext.count + 1))
        let suffix = ext.isEmpty ? "" : "." + ext
        for n in 1...BrowserDownloadNaming.maxVariants {
            let name = n == 1 ? clean : "\(stem) (\(n))\(suffix)"
            if !taken.contains(name), !exists(name, in: fd) { return name }
        }
        // Unlike the old timestamp-only fallback, even this branch checks for
        // a collision. A bounded failure never overwrites a person's file.
        for _ in 0..<32 {
            let name = "\(stem) (\(UUID().uuidString))\(suffix)"
            if !taken.contains(name), !exists(name, in: fd) { return name }
        }
        throw NativeRPCError(code: "download-destination", message: "A free download name could not be reserved.")
    }

    final class Reservation: @unchecked Sendable {
        let folder: URL
        let finalName: String
        let directoryFD: Int32
        let stageFD: Int32
        let stageName: String
        var stageURL: URL { folder.appendingPathComponent(stageName).appendingPathComponent("payload") }

        init(folder: URL, suggested: String, taken: Set<String>) throws {
            let parent = try BackendBrowserDownloadsStorage.directory(folder, create: true)
            do {
                let final = try BackendBrowserDownloadsStorage.candidate(suggested, in: parent, taken: taken)
                let stage = ".td-download-" + UUID().uuidString
                guard mkdirat(parent, stage, 0o700) == 0 else { throw BackendBrowserDownloadsStorage.failure("The private download staging folder could not be made") }
                let child = openat(parent, stage, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { _ = unlinkat(parent, stage, AT_REMOVEDIR); throw BackendBrowserDownloadsStorage.failure("The private download staging folder could not be opened") }
                self.folder = folder; finalName = final; directoryFD = parent; stageFD = child; stageName = stage
            } catch { Darwin.close(parent); throw error }
        }
        deinit { Darwin.close(stageFD); Darwin.close(directoryFD) }

        func verifyStagePath() throws {
            let current = try BackendBrowserDownloadsStorage.directory(folder.appendingPathComponent(stageName), create: false)
            defer { Darwin.close(current) }
            var a = stat(), b = stat()
            guard fstat(current, &a) == 0, fstat(stageFD, &b) == 0, a.st_ino == b.st_ino, a.st_dev == b.st_dev else {
                throw NativeRPCError(code: "download-destination", message: "The download folder changed while this file was moving.")
            }
        }

        func commit(taken: Set<String>) throws -> LandedFile {
            try verifyStagePath()
            let input = openat(stageFD, "payload", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard input >= 0 else { throw BackendBrowserDownloadsStorage.failure("WebKit did not leave a readable download file") }
            defer { Darwin.close(input) }
            var source = stat()
            guard fstat(input, &source) == 0, (source.st_mode & S_IFMT) == S_IFREG else {
                throw NativeRPCError(code: "download-destination", message: "The download payload is not an ordinary file.")
            }
            var name = finalName
            for _ in 0..<32 {
                let receipt = try LandedFile(folder: folder, name: name, parentFD: directoryFD, identity: source)
                if renameatx_np(stageFD, "payload", directoryFD, name, UInt32(RENAME_EXCL)) == 0 {
                    var linked = stat()
                    guard fstatat(directoryFD, name, &linked, AT_SYMLINK_NOFOLLOW) == 0,
                          (linked.st_mode & S_IFMT) == S_IFREG, linked.st_ino == source.st_ino, linked.st_dev == source.st_dev else {
                        _ = unlinkat(directoryFD, name, 0)
                        throw NativeRPCError(code: "download-destination", message: "The staged download changed before it could be saved.")
                    }
                    guard fsync(input) == 0, fsync(directoryFD) == 0 else { throw ArrivalReceiveFailure.diskIO }
                    receipt.publishedIdentity(linked)
                    cleanup()
                    return receipt
                }
                guard errno == EEXIST else { throw BackendBrowserDownloadsStorage.failure("The completed download could not be saved") }
                name = try BackendBrowserDownloadsStorage.candidate(finalName, in: directoryFD, taken: taken)
            }
            throw NativeRPCError(code: "download-destination", message: "The download destination kept changing; the staged file was retained.")
        }

        func cleanup() {
            _ = unlinkat(stageFD, "payload", 0)
            var held = stat(), current = stat()
            if fstat(stageFD, &held) == 0, fstatat(directoryFD, stageName, &current, AT_SYMLINK_NOFOLLOW) == 0,
               (current.st_mode & S_IFMT) == S_IFDIR, held.st_ino == current.st_ino, held.st_dev == current.st_dev {
                _ = unlinkat(directoryFD, stageName, AT_REMOVEDIR)
            }
        }
    }

    final class LandedFile: @unchecked Sendable {
        let folder: URL
        let name: String
        let parentFD: Int32
        let device: dev_t
        let inode: ino_t
        let size: Int64
        private(set) var modifiedSeconds: Int64
        private(set) var modifiedNanos: Int64
        private(set) var changedSeconds: Int64
        private(set) var changedNanos: Int64
        var url: URL { folder.appendingPathComponent(name) }
        init(folder: URL, name: String, parentFD: Int32, identity: stat) throws {
            let copy = fcntl(parentFD, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { throw BackendBrowserDownloadsStorage.failure("The completed download could not be retained") }
            self.folder = folder; self.name = name; self.parentFD = copy
            device = identity.st_dev; inode = identity.st_ino; size = max(0, Int64(identity.st_size))
            modifiedSeconds = Int64(identity.st_mtimespec.tv_sec); modifiedNanos = Int64(identity.st_mtimespec.tv_nsec)
            changedSeconds = Int64(identity.st_ctimespec.tv_sec); changedNanos = Int64(identity.st_ctimespec.tv_nsec)
        }
        /// The reservation calls this before the receipt escapes to its owner or a digest task.
        func publishedIdentity(_ info: stat) {
            modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
            modifiedNanos = Int64(info.st_mtimespec.tv_nsec)
            changedSeconds = Int64(info.st_ctimespec.tv_sec)
            changedNanos = Int64(info.st_ctimespec.tv_nsec)
        }
        deinit { Darwin.close(parentFD) }
        func open() throws -> Int32 {
            let file = openat(parentFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard file >= 0 else { throw BackendBrowserDownloadsStorage.failure("The downloaded file is no longer available") }
            var info = stat()
            guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_dev == device, info.st_ino == inode, info.st_size == size,
                Int64(info.st_mtimespec.tv_sec) == modifiedSeconds, Int64(info.st_mtimespec.tv_nsec) == modifiedNanos,
                Int64(info.st_ctimespec.tv_sec) == changedSeconds, Int64(info.st_ctimespec.tv_nsec) == changedNanos else {
                Darwin.close(file)
                throw NativeRPCError(code: "download-changed", message: "The downloaded file was replaced; this operation was refused.")
            }
            return file
        }
        func removeOwnedCopy() throws {
            let file = try open(); Darwin.close(file)
            guard unlinkat(parentFD, name, 0) == 0 else { throw BackendBrowserDownloadsStorage.failure("The delivered local copy could not be removed") }
        }
        func digest() throws -> String {
            let fd = try open(); defer { Darwin.close(fd) }
            var hash = SHA256()
            var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
            while true {
                try Task.checkCancellation()
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count < 0 { if errno == EINTR { continue }; throw BackendBrowserDownloadsStorage.failure("The completed download could not be read for its digest") }
                if count == 0 { break }
                hash.update(data: Data(buffer.prefix(count)))
            }
            let checked = try open(); Darwin.close(checked)
            return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    static func readLedger(root: URL) throws -> Data? {
        let dir = try directory(root, create: true); defer { Darwin.close(dir) }
        let fd = openat(dir, "browser-downloads.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw failure("The download history could not be read") }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw NativeRPCError(code: "download-history", message: "The saved download history is not an ordinary file.")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes = try handle.readToEnd() ?? Data()
        return bytes
    }

    static func writeLedger(_ data: Data, root: URL) throws {
        let dir = try directory(root, create: true); defer { Darwin.close(dir) }
        let temporary = ".browser-downloads-" + UUID().uuidString + ".tmp"
        let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure("The download history could not be staged") }
        defer { Darwin.close(fd); _ = unlinkat(dir, temporary, 0) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        guard fsync(fd) == 0, renameat(dir, temporary, dir, "browser-downloads.json") == 0 else { throw failure("The download history could not be saved") }
        guard fsync(dir) == 0, try readLedger(root: root) == data else {
            throw ArrivalBrowserHistoryFailure.verificationFailed
        }
    }

    static func readableFile(_ url: URL) throws -> (receipt: LandedFile, executable: Bool) {
        _ = try validPath(url.path)
        let dir = try directory(url.deletingLastPathComponent(), create: false); defer { Darwin.close(dir) }
        let fd = openat(dir, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failure("That downloaded file is not there any more") }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw NativeRPCError(code: "download-file", message: "That downloaded path is not an ordinary file.")
        }
        return (try LandedFile(folder: url.deletingLastPathComponent(), name: url.lastPathComponent, parentFD: dir, identity: info), info.st_mode & 0o111 != 0)
    }

    static func failure(_ message: String) -> NativeRPCError {
        NativeRPCError(code: "download-filesystem", message: "\(message) (POSIX status \(errno)).")
    }
}


extension BackendBrowserDownloadsStorage {
  struct FileIdentity: Codable, Equatable, Sendable {
    let device: Int64
    let inode: UInt64
    let bytes: Int64
    let modifiedSeconds: Int64
    let modifiedNanos: Int64
    let changedSeconds: Int64
    let changedNanos: Int64
    init(_ file: LandedFile) throws {
      let fd = try file.open(); defer { Darwin.close(fd) }
      device = Int64(file.device); inode = UInt64(file.inode); bytes = file.size
      modifiedSeconds = file.modifiedSeconds; modifiedNanos = file.modifiedNanos
      changedSeconds = file.changedSeconds; changedNanos = file.changedNanos
    }
    private enum CodingKeys: String, CodingKey {
      case device, inode, bytes, modifiedSeconds, modifiedNanos, changedSeconds, changedNanos
    }
    init(from decoder: Decoder) throws {
      let values = try decoder.container(keyedBy: CodingKeys.self)
      func signed(_ key: CodingKeys) throws -> Int64 {
        guard let value = Int64(try values.decode(String.self, forKey: key)) else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        return value
      }
      device = try signed(.device)
      guard let inodeValue = UInt64(try values.decode(String.self, forKey: .inode)) else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
      inode = inodeValue; bytes = try signed(.bytes)
      modifiedSeconds = try signed(.modifiedSeconds); modifiedNanos = try signed(.modifiedNanos)
      changedSeconds = try signed(.changedSeconds); changedNanos = try signed(.changedNanos)
    }
    func encode(to encoder: Encoder) throws {
      var values = encoder.container(keyedBy: CodingKeys.self)
      try values.encode(String(device), forKey: .device); try values.encode(String(inode), forKey: .inode)
      try values.encode(String(bytes), forKey: .bytes)
      try values.encode(String(modifiedSeconds), forKey: .modifiedSeconds); try values.encode(String(modifiedNanos), forKey: .modifiedNanos)
      try values.encode(String(changedSeconds), forKey: .changedSeconds); try values.encode(String(changedNanos), forKey: .changedNanos)
    }
    func matches(_ file: LandedFile) throws -> Bool { self == (try FileIdentity(file)) }
  }

  /// The same authoritative ledger, now framed a row at a time. Only the legacy migration
  /// decodes a whole envelope. Newly written histories never assemble it into one Data value.
  struct Snapshot: Equatable, Sendable {
    var destination = BackendBrowserDownloadDestination()
    var rows: [BackendBrowserDownloadRow] = []
    var retainedRows: [BackendBrowserDownloadRow] = []
    var legacyOriginals: NativeRPCValue = .null
    var metadataOriginals: [BackendArrivalBrowserDownloadOriginals.Metadata] = []
    var manifests: [BackendArrivalBrowserDownloadOriginals.Manifest] = []
    var subject: String?
    var sourceID = UUID().uuidString.lowercased()
    var retiredProfiles: Set<String> = []
    static func == (a: Self, b: Self) -> Bool {
      a.destination == b.destination && a.rows == b.rows && a.retainedRows == b.retainedRows
        && CloudValue(a.legacyOriginals) == CloudValue(b.legacyOriginals) && a.manifests == b.manifests
        && a.metadataOriginals == b.metadataOriginals && a.subject == b.subject && a.sourceID == b.sourceID && a.retiredProfiles == b.retiredProfiles
    }
  }

  private static let ledgerFormat = "td-browser-downloads-2"

  static func readSnapshot(root: URL, closedMessage: String = "The app closed while this was moving.") throws -> Snapshot? {
    let directory = try directory(root, create: false); defer { Darwin.close(directory) }
    let fd = openat(directory, "browser-downloads.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0, errno == ENOENT { return nil }
    guard fd >= 0 else { throw failure("The download ledger could not be opened") }
    defer { Darwin.close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
    var snapshot = Snapshot()
    var header = false, finished = false, legacy = false, lineCount = 0
    var digest = SHA256(), rowIDs = Set<String>(), retainedIDs = Set<String>(), manifestIDs = Set<String>(), metadataIDs = Set<String>()
    try lines(fd) { line in
      if !header {
        guard let raw = try? NativeRPCValue.parseJSON(line, maximumBytes: Int.max), raw["format"].string == ledgerFormat else {
          legacy = true; return false
        }
        header = true
        snapshot.destination = try .read(raw["destination"])
        snapshot.subject = raw["subject"].string
        guard let id = raw["sourceID"].string, UUID(uuidString: id) != nil else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        snapshot.sourceID = id
        snapshot.retiredProfiles = Set(try raw["retiredProfiles"].requireArray("retired profiles").map { try $0.requireString("profile") })
      } else {
        guard !finished else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        let raw = try NativeRPCValue.parseJSON(line, maximumBytes: Int.max)
        switch raw["type"].string {
        case "row":
          guard let row = BackendBrowserDownloadRow.read(raw["value"], closedMessage: closedMessage), rowIDs.insert(row.id).inserted else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
          snapshot.rows.append(row)
        case "retainedRow":
          guard let row = BackendBrowserDownloadRow.read(raw["value"], closedMessage: closedMessage), retainedIDs.insert(row.id).inserted else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
          snapshot.retainedRows.append(row)
        case "metadata":
          let value = try JSONDecoder().decode(BackendArrivalBrowserDownloadOriginals.Metadata.self, from: raw["value"].encodedJSON())
          try value.validate()
          guard metadataIDs.insert(BackendArrivalBrowserDownloadOriginals.key(value.entry)).inserted else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
          snapshot.metadataOriginals.append(value)
        case "manifest":
          let value = try JSONDecoder().decode(BackendArrivalBrowserDownloadOriginals.Manifest.self, from: raw["value"].encodedJSON())
          try value.validate()
          guard manifestIDs.insert(value.id + ":" + value.revision).inserted else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
          snapshot.manifests.append(value)
        case "legacyOriginals":
          guard snapshot.legacyOriginals.isNullish else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
          snapshot.legacyOriginals = raw["value"]
          _ = try BackendArrivalB7Originals(value: snapshot.legacyOriginals)
        case "end":
          let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
          guard raw["lines"].string == String(lineCount), raw["sha256"].string == hash else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
          finished = true; return true
        default: throw ArrivalBrowserHistoryFailure.incompleteInventory
        }
      }
      digest.update(data: line); digest.update(data: Data([10])); lineCount += 1
      return true
    }
    if legacy {
      guard let bytes = try readLedger(root: root) else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
      let raw = try NativeRPCValue.parseJSON(bytes, maximumBytes: Int.max)
      snapshot.destination = try .read(raw["destination"])
      let items = try raw["items"].requireArray("download rows")
      for item in items {
        guard let row = BackendBrowserDownloadRow.read(item, closedMessage: closedMessage), rowIDs.insert(row.id).inserted else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        snapshot.rows.append(row)
      }
      snapshot.legacyOriginals = raw["arrivalOriginals"]
      _ = try BackendArrivalB7Originals(value: snapshot.legacyOriginals)
      return snapshot
    }
    guard header, finished else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
    return snapshot
  }

  static func writeSnapshot(_ snapshot: Snapshot, root: URL) throws {
    guard UUID(uuidString: snapshot.sourceID) != nil,
      Set(snapshot.rows.map(\.id)).count == snapshot.rows.count,
      Set(snapshot.retainedRows.map(\.id)).count == snapshot.retainedRows.count,
      Set(snapshot.manifests.map { $0.id + ":" + $0.revision }).count == snapshot.manifests.count,
      Set(snapshot.metadataOriginals.map { BackendArrivalBrowserDownloadOriginals.key($0.entry) }).count == snapshot.metadataOriginals.count else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
    for manifest in snapshot.manifests { try manifest.validate() }
    for metadata in snapshot.metadataOriginals { try metadata.validate() }
    _ = try BackendArrivalB7Originals(value: snapshot.legacyOriginals)
    let directory = try directory(root, create: true); defer { Darwin.close(directory) }
    let temporary = ".browser-downloads-" + UUID().uuidString + ".tmp"
    let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw failure("The download ledger could not be staged") }
    defer { Darwin.close(fd); _ = unlinkat(directory, temporary, 0) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    var hash = SHA256(), count = 0
    func emit(_ value: NativeRPCValue, hashed: Bool = true) throws {
      var data = try value.encodedJSON(); data.append(10)
      try handle.write(contentsOf: data)
      if hashed { hash.update(data: data); count += 1 }
    }
    try emit(.object([.init("format", .string(ledgerFormat)), .init("sourceID", .string(snapshot.sourceID)),
      .init("subject", snapshot.subject.map(NativeRPCValue.string) ?? .null), .init("destination", snapshot.destination.wireValue),
      .init("retiredProfiles", .array(snapshot.retiredProfiles.sorted().map(NativeRPCValue.string)))]))
    for row in snapshot.rows { try emit(.object([.init("type", .string("row")), .init("value", row.wireValue)])) }
    for row in snapshot.retainedRows { try emit(.object([.init("type", .string("retainedRow")), .init("value", row.wireValue)])) }
    for manifest in snapshot.manifests {
      try manifest.validate()
      let value = try NativeRPCValue.parseJSON(JSONEncoder().encode(manifest), maximumBytes: Int.max)
      try emit(.object([.init("type", .string("manifest")), .init("value", value)]))
    }
    for metadata in snapshot.metadataOriginals {
      let value = try NativeRPCValue.parseJSON(JSONEncoder().encode(metadata), maximumBytes: Int.max)
      try emit(.object([.init("type", .string("metadata")), .init("value", value)]))
    }
    if !snapshot.legacyOriginals.isNullish {
      try emit(.object([.init("type", .string("legacyOriginals")), .init("value", snapshot.legacyOriginals)]))
    }
    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
    try emit(.object([.init("type", .string("end")), .init("lines", .string(String(count))), .init("sha256", .string(digest))]), hashed: false)
    guard fsync(fd) == 0, renameat(directory, temporary, directory, "browser-downloads.json") == 0,
      fsync(directory) == 0 else { throw ArrivalReceiveFailure.diskIO }
    // Reads and validates every framed row, including its independently computed footer digest.
    guard let readback = try readSnapshot(root: root), readback.manifests == snapshot.manifests, readback.metadataOriginals == snapshot.metadataOriginals,
      readback.rows.map(\.id) == snapshot.rows.map(\.id), readback.subject == snapshot.subject,
      readback.sourceID == snapshot.sourceID, readback.destination == snapshot.destination,
      readback.legacyOriginals == snapshot.legacyOriginals, readback.retainedRows.map(\.id) == snapshot.retainedRows.map(\.id) else { throw ArrivalBrowserHistoryFailure.verificationFailed }
  }

  private static func lines(_ fd: Int32, consume: (Data) throws -> Bool) throws {
    var pending = Data(), buffer = [UInt8](repeating: 0, count: CloudArrivalBundle.readBufferBytes)
    while true {
      let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { throw ArrivalReceiveFailure.diskIO }
      if count == 0 { break }
      pending.append(contentsOf: buffer.prefix(count))
      while let end = pending.firstIndex(of: 10) {
        let line = Data(pending[..<end]); pending.removeSubrange(...end)
        guard !line.isEmpty else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
        if try !consume(line) { return }
      }
    }
    if !pending.isEmpty {
      // Legacy compact JSON did not require a trailing newline. Framed commits do.
      guard try !consume(pending) else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
    }
  }

  static func write(_ fd: Int32, bytes: Data, offset: Int64) throws {
    guard offset >= 0, Int64(bytes.count) <= Int64.max - offset else { throw ArrivalReceiveFailure.diskIO }
    try bytes.withUnsafeBytes { buffer in
      var done = 0
      while done < bytes.count {
        try Task.checkCancellation()
        let count = pwrite(fd, buffer.baseAddress?.advanced(by: done), bytes.count - done, off_t(offset + Int64(done)))
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw ArrivalReceiveFailure.diskIO }
        done += count
      }
    }
  }

  static func digest(_ fd: Int32) throws -> (Int64, String) {
    var offset: Int64 = 0, hash = SHA256()
    var buffer = [UInt8](repeating: 0, count: CloudArrivalBundle.readBufferBytes)
    while true {
      try Task.checkCancellation()
      let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(offset)) }
      if count < 0, errno == EINTR { continue }
      guard count >= 0 else { throw ArrivalReceiveFailure.diskIO }
      if count == 0 { break }
      hash.update(data: Data(buffer.prefix(count))); offset += Int64(count)
    }
    return (offset, hash.finalize().map { String(format: "%02x", $0) }.joined())
  }

  static func recoverPublication(target: URL, staging: URL?, identity: FileIdentity, hash: String) throws -> LandedFile {
    let targetDirectory = try directory(target.deletingLastPathComponent(), create: false)
    defer { Darwin.close(targetDirectory) }
    if !exists(target.lastPathComponent, in: targetDirectory) {
      guard let staging else { throw BackendArrivalBrowserDownloadOriginals.Failure.pendingReadback }
      let source = try readableFile(staging).receipt
      guard Int64(source.device) == identity.device, UInt64(source.inode) == identity.inode,
        source.size == identity.bytes, try source.digest() == "sha256:" + hash else { throw BackendArrivalBrowserDownloadOriginals.Failure.changedOriginal }
      guard renameatx_np(source.parentFD, source.name, targetDirectory, target.lastPathComponent, UInt32(RENAME_EXCL)) == 0,
        fsync(targetDirectory) == 0, fsync(source.parentFD) == 0 else { throw ArrivalReceiveFailure.diskIO }
    }
    let current = try readableFile(target).receipt
    guard Int64(current.device) == identity.device, UInt64(current.inode) == identity.inode,
      current.size == identity.bytes, try current.digest() == "sha256:" + hash else { throw BackendArrivalBrowserDownloadOriginals.Failure.changedOriginal }
    return current
  }

  static func install(_ source: Int32, entry: ArrivalEntry, target: URL) throws -> LandedFile {
    _ = try validPath(target.path)
    guard PortablePath.validSegment(target.lastPathComponent) else { throw ArrivalReceiveFailure.unsafePath }
    let directory = try directory(target.deletingLastPathComponent(), create: true)
    defer { Darwin.close(directory) }
    if exists(target.lastPathComponent, in: directory) {
      let existing = try readableFile(target).receipt
      guard existing.size == entry.rawBytes.value, try existing.digest() == "sha256:" + entry.rawSha256 else { throw BackendArrivalBrowserDownloadOriginals.Failure.changedOriginal }
      return existing
    }
    let temporary = ".td-download-" + UUID().uuidString
    let fd = openat(directory, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw ArrivalReceiveFailure.diskIO }
    defer { Darwin.close(fd); _ = unlinkat(directory, temporary, 0) }
    var offset: Int64 = 0
    while offset < entry.rawBytes.value {
      var bytes = Data(count: Int(min(Int64(CloudArrivalBundle.readBufferBytes), entry.rawBytes.value - offset)))
      let count = bytes.withUnsafeMutableBytes { pread(source, $0.baseAddress, $0.count, off_t(offset)) }
      if count < 0, errno == EINTR { continue }
      guard count > 0 else { throw ArrivalReceiveFailure.diskIO }
      bytes.count = count; try write(fd, bytes: bytes, offset: offset); offset += Int64(count)
    }
    guard try digest(fd) == (entry.rawBytes.value, entry.rawSha256), fsync(fd) == 0 else { throw ArrivalReceiveFailure.ownerVerification }
    guard renameatx_np(directory, temporary, directory, target.lastPathComponent, UInt32(RENAME_EXCL)) == 0,
      fsync(directory) == 0 else { throw ArrivalReceiveFailure.diskIO }
    let landed = try readableFile(target).receipt
    guard try landed.digest() == "sha256:" + entry.rawSha256 else { throw ArrivalReceiveFailure.ownerVerification }
    return landed
  }
}
