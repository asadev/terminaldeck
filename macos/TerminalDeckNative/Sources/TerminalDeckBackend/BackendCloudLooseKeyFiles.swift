import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// One file is one saved item. Protected range records are attachment material for that
/// item, not separate delete/Bin objects. The existing logical adapter carries both.
public actor BackendCloudLooseKeyFiles: CloudSecretsLogicalStore, CloudSecretsKeyedStore {
  public nonisolated static let looseSourceId = "key-files"
  public nonisolated let sourceId = BackendCloudLooseKeyFiles.looseSourceId
  public nonisolated let inventoryRow = "I25"
  public nonisolated let domain = CloudSecretsDomain.project
  struct SSHLine: Codable, Equatable, Sendable {
    struct Reference: Codable, Equatable, Sendable { let path: PortablePath; let suffix: String }
    let line: Int
    let directive: String
    let references: [Reference]
  }
  struct File: Codable, Equatable, Sendable {
    let path: PortablePath
    let sha256: String
    let bytes: Int64
    let count: Int
    let mode: UInt16
    let ssh: [SSHLine]?
    var base: String? = nil
  }
  struct Part: Codable, Equatable, Sendable {
    let parent: String
    let sha256: String
    let bytes: Int64
    let n: Int
    let count: Int
    let data: Data
    var retired = false
  }
  private let paths: @Sendable () async throws -> BackendArrivalPaths
  private let roots: @Sendable () async throws -> [String]
  private let stateRoot: URL
  private var state: URL
  private let requireWriter: @Sendable () throws -> Void
  private let excludedRoots: [String]
  private let credentialFiles: @Sendable () async throws -> [String]
  private let ownedFiles: @Sendable () async throws -> [String]
  private var keys: CloudSecretsStoreKeys?
  private let now: @Sendable () -> Int64
  public init(stateRoot: URL, paths: @escaping @Sendable () async throws -> BackendArrivalPaths,
    roots: @escaping @Sendable () async throws -> [String], excluding: [URL] = [],
    credentialFiles: @escaping @Sendable () async throws -> [String] = { [] },
    ownedFiles: @escaping @Sendable () async throws -> [String] = { [] },
    requireWriter: @escaping @Sendable () throws -> Void,
    now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
    let directoryNames = BackendArrivalDirectoryNames()
    self.paths = {
      let current = try await paths()
      return current.reusingDirectoryNames(directoryNames)
    }
    self.roots = roots
    self.stateRoot = stateRoot.appendingPathComponent("loose-key-parts", isDirectory: true)
    self.state = self.stateRoot
    self.requireWriter = requireWriter; self.credentialFiles = credentialFiles; self.ownedFiles = ownedFiles
    self.excludedRoots = ([stateRoot] + excluding).map { Self.diskPath($0.standardizedFileURL.path) }
    self.now = now
  }

  // MARK: Where the key files are (15 Dec 2026, CPU-SAMPLE-0.23.6.15)

  /// Every capture walked all the folders again: 33,776 names in 3,414 folders on his MacBook (four project folders,
  /// .ssh, .aws, .config, .gnupg, private_keys), a full core for minutes, and it was asked for by the 10-minute look, every
  /// project change, every reconnect, the sync's inventory, the sealed shelf's rounds, the Cloud page's list and every
  /// arrival. Now the walk's answer is kept and used again while nothing it rests on can have changed:
  /// - the same folders to look in, the same projects and the same left-out places (else: walk now);
  /// - every file it found still a plain file, every SSH config it read the same bytes, every name it was asked about
  ///   outside the folders it listed still what it was (else: walk now; this owner's own writes forget it too);
  /// - within `walkGap` of the last walk or check: used as it is (never two walks back to back);
  /// - after that, only when every folder it listed is still as it was just before it was listed (no name added, removed
  ///   or renamed in any of them), it was not changing while walked, and it is younger than `walkLongest`.
  /// A new key file in a folder already walked is therefore seen within 10 minutes (the existing 10-minute look), not at
  /// the next of the many asks. A file's bytes are read at every capture, as before.
  struct Walked: Sendable {
    let inputs: [String]
    let at: Int64
    var checkedAt: Int64
    let discovery: BackendArrivalKeys.Discovery
    /// Where each found file is on this disk.
    let found: [String]
    /// Each SSH config the walk read, by place: the hash of its bytes ("" when it could not be read).
    let configurations: [String: String]
    let listed: [String: BackendArrivalKeys.Disk.Walk.Stamp]
    let asked: [String: BackendArrivalKeys.Node]
    let vouched: Bool
  }
  nonisolated static let walkGap: Int64 = 600_000
  nonisolated static let walkLongest: Int64 = 3_600_000
  private var walked: Walked?
  /// Tests: how many times the folders were walked.
  private(set) var walks = 0
  /// The count of names that cannot travel last written to the log (it is written again only when it changes).
  private var saidUnportable = 0
  /// The count of found files the safe reader refuses (a hard link, or a folder above that cannot be opened safely), last
  /// written to the log.
  private var saidUnreadable = 0

  private func discover(_ paths: BackendArrivalPaths, roots: [String], excludedRoots: [String]) throws -> BackendArrivalKeys.Discovery {
    let anchors: [String] = paths.anchors.map { anchor in
      [anchor.identity.anchor.rawValue, anchor.identity.projectId ?? "", anchor.identity.rootId ?? "", anchor.localPath].joined(separator: "\u{0}")
    }
    let inputs: [String] = roots + ["\u{0}"] + anchors + ["\u{0}"] + excludedRoots
    let at = now()
    if var last = walked, last.inputs == inputs, at >= last.at, at - last.at < Self.walkLongest, Self.stillHolds(last) {
      if at >= last.checkedAt, at - last.checkedAt < Self.walkGap { return last.discovery }
      if last.vouched, last.listed.allSatisfy({ BackendArrivalKeys.Disk.Walk.Stamp.now($0.key) == $0.value }) {
        last.checkedAt = at; walked = last
        return last.discovery
      }
    }
    walked = nil
    let started = Date().timeIntervalSince1970
    let disk = BackendArrivalKeys.Disk.Walk(), reads = Reads(), outside = Outside(excludedRoots)
    // Found with one listing per folder; every file found is projected again with the plain `paths` before it is read.
    let walking = try paths.forOneWalk()
    let discovery = try BackendArrivalW3Keys.discovery(roots: roots,
      ports: .init(paths: walking, node: { try disk.node($0) }, children: { try disk.children($0) }, configuration: { found in
        let local: String
        do { local = try paths.project(paths.export(found)) } catch { reads.unknown(); throw error }
        let bytes: Data
        do { bytes = try BackendArrivalKeys.Disk.read(local) } catch { reads.add(local, ""); throw error }
        reads.add(local, BackendArrivalKeys.Disk.hash(bytes))
        guard let text = String(data: bytes, encoding: .utf8) else { throw CloudFailure.invalidRequest }
        let lines = try text.components(separatedBy: "\n").filter { line in
          let words = try BackendArrivalSSH.words(line)
          guard let name = words.first?.lowercased(), ["identityfile", "include"].contains(name) else { return true }
          // Runtime SSH tokens are portable expressions. Files beneath the declared roots
          // are already walked; do not turn an unexpanded expression into a missing file.
          return !words.dropFirst().contains { $0.contains("%") || $0.contains("$") }
        }
        return Data(lines.joined(separator: "\n").utf8)
      }, excluded: { path in
        guard let local = try? walking.project(path) else { return true }
        return outside.contains(local)
      }))
    let record = disk.record, configurations = reads.all
    // A folder that changed in the 2 s before the walk (or during it) cannot vouch for itself by its times.
    let changing = record.listed.values.contains(where: { $0.since(started - 2) })
    let places: [String] = discovery.locations.compactMap { try? walking.project($0.file) }
    walks += 1
    // r12-keys-names: names that cannot travel are left out one by one (`Discovery.unportable`); every other key file is
    // kept. One plain line when their count changes: a number only, never a name or a path (a path can be a credential).
    if discovery.unportable != saidUnportable {
      saidUnportable = discovery.unportable
      if discovery.unportable > 0 {
        let count = discovery.unportable
        let names = count == 1 ? "name holds" : "names hold", them = count == 1 ? "it is" : "they are"
        CloudSyncDiagnostics.shared.info("key files: \(count) \(names) a ':' or '\\' and cannot go to Cloud; \(them) left out, the other key files go on")
      }
    }
    walked = Walked(inputs: inputs, at: at, checkedAt: at, discovery: discovery, found: places, configurations: configurations.read,
      listed: record.listed, asked: record.asked, vouched: record.whole && configurations.whole && !changing)
    return discovery
  }
  /// The few things the last answer rests on besides its folders, looked at one by one.
  private nonisolated static func stillHolds(_ last: Walked) -> Bool {
    last.found.allSatisfy { (try? BackendArrivalKeys.Disk.node($0)) == .file }
      && last.configurations.allSatisfy { ((try? BackendArrivalKeys.Disk.read($0.key)).map(BackendArrivalKeys.Disk.hash) ?? "") == $0.value }
      && last.asked.allSatisfy { (try? BackendArrivalKeys.Disk.node($0.key)) == $0.value }
  }
  /// The SSH configs one walk read.
  private final class Reads: @unchecked Sendable {
    private let lock = NSLock()
    private var read: [String: String] = [:], whole = true
    func add(_ local: String, _ hash: String) { lock.withLock { read[local] = hash } }
    func unknown() { lock.withLock { whole = false } }
    var all: (read: [String: String], whole: Bool) { lock.withLock { (read, whole) } }
  }
  /// The left-out places for ONE walk. `diskPath` resolved the folder part of every name with realpath (every part of the
  /// path looked up again) and built URLs for it; here each folder is resolved once and its names are joined to it, the
  /// same way. Anything but a plain absolute path goes the plain way.
  private final class Outside: @unchecked Sendable {
    private let roots: [String]
    private let lock = NSLock()
    private var folders: [String: String?] = [:]
    init(_ roots: [String]) { self.roots = roots }
    func contains(_ local: String) -> Bool { BackendCloudLooseKeyFiles.within(disk(local), roots) }
    private func disk(_ local: String) -> String {
      guard local.hasPrefix("/"), local != "/", !local.hasSuffix("/"), !local.contains("\0"), let slash = local.lastIndex(of: "/"),
        !local.split(separator: "/", omittingEmptySubsequences: false).dropFirst().contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
      else { return BackendCloudLooseKeyFiles.diskPath(local) }
      let folder = slash == local.startIndex ? "/" : String(local[..<slash])
      let name = String(local[local.index(after: slash)...])
      let resolved: String?
      if let held = lock.withLock({ folders[folder] }) { resolved = held }
      else {
        resolved = Self.resolve(folder)
        lock.withLock { folders[folder] = .some(resolved) }
      }
      guard let base = resolved else { return BackendCloudLooseKeyFiles.diskPath(local) }
      return (base as NSString).appendingPathComponent(name)
    }
    /// `diskPath`'s folder part: the nearest existing folder resolved with realpath, the missing names after it kept.
    private static func resolve(_ folder: String) -> String? {
      var tail: [String] = [], current = URL(fileURLWithPath: folder, isDirectory: true)
      while current.path != "/", !FileManager.default.fileExists(atPath: current.path) {
        tail.insert(current.lastPathComponent, at: 0); current = current.deletingLastPathComponent()
      }
      guard let real = realpath(current.path, nil) else { return nil }
      defer { free(real) }
      return tail.reduce(String(cString: real)) { ($0 as NSString).appendingPathComponent($1) }
    }
  }
  /// A path as the disk names it: its existing folder part resolved with realpath (so `/tmp` and `/private/tmp`,
  /// or `/var` and `/private/var`, are one place; Foundation's resolvingSymlinksInPath strips `/private`, while
  /// owners such as the project secret files report realpath), and the last name kept as written, so a link at
  /// the end is never followed.
  nonisolated static func diskPath(_ path: String) -> String {
    let url = URL(fileURLWithPath: path).standardizedFileURL
    if url.path == "/" { return "/" }
    var tail = [url.lastPathComponent], folder = url.deletingLastPathComponent()
    while folder.path != "/", !FileManager.default.fileExists(atPath: folder.path) {
      tail.insert(folder.lastPathComponent, at: 0); folder = folder.deletingLastPathComponent()
    }
    guard let real = realpath(folder.path, nil) else { return url.path }
    defer { free(real) }
    return tail.reduce(String(cString: real)) { ($0 as NSString).appendingPathComponent($1) }
  }
  nonisolated static func excluded(_ local: String, by roots: [String]) -> Bool { within(diskPath(local), roots) }
  /// `disk`: a path as `diskPath` gives it.
  nonisolated static func within(_ disk: String, _ roots: [String]) -> Bool {
    roots.contains { disk == $0 || disk.hasPrefix($0 == "/" ? "/" : $0 + "/") }
  }
  public nonisolated static func projectRoot(_ registered: String, home: String) throws -> String? {
    switch BackendProjectSecretFilesRules.realRoot(registered, home: home) {
    case .ok(let root): return root.path
    case .missing: return nil
    case .forbidden: throw CloudFailure.unsafeConfiguration
    }
  }
  public func use(keys: CloudSecretsStoreKeys?) {
    self.keys = keys
    if let keys { state = stateRoot.appendingPathComponent(keys.shared(Data("loose-file-account".utf8)), isDirectory: true) }
  }
  private func id(_ path: PortablePath, keys: CloudSecretsStoreKeys) throws -> String {
    // Canonical (ordered) bytes: a plain JSONEncoder may order keys differently per encode, so one path got two ids.
    keys.shared(try CloudWire.canonical(path))
  }
  private func partID(_ part: Part, keys: CloudSecretsStoreKeys) -> String {
    part.parent + "/part/" + String(part.n)
  }
  private func check(_ expected: CloudSecretsStoreKeys) throws {
    guard let keys, keys.epoch == expected.epoch,
      keys.shared(Data("key-file-owner".utf8)) == expected.shared(Data("key-file-owner".utf8)) else { throw CloudFailure.secretsLocked }
    try requireWriter()
  }
  private func save(_ bytes: Data, slot: String, keys: CloudSecretsStoreKeys) throws {
    try check(keys)
    let encrypted = try AES.GCM.seal(bytes, using: keys.local)
    guard let combined = encrypted.combined else { throw CloudFailure.checksumMismatch }
    try BackendProjectSecretFilesStore.writePrivate(combined, to: state.appendingPathComponent(slot), root: state, keepingExisting: { current in
      (try? AES.GCM.open(AES.GCM.SealedBox(combined: current), using: keys.local)) == bytes
    })
  }
  private func read(_ slot: String, keys: CloudSecretsStoreKeys, maximum: Int = 32 * 1024) throws -> Data? {
    guard let encrypted = try BackendAccountFiles.boundedRead(state.appendingPathComponent(slot), maximum: maximum) else { return nil }
    return try AES.GCM.open(AES.GCM.SealedBox(combined: encrypted), using: keys.local)
  }
  private func slot(_ part: Part, keys: CloudSecretsStoreKeys) -> String {
    keys.shared(Data((part.parent + "/" + part.sha256).utf8)) + "-" + String(part.n)
  }
  public func capture() async throws -> [CloudSecretRecord] {
    guard let keys else { throw CloudFailure.secretsLocked }
    // Project registration can follow protected download. Revisit retained files through
    // the same owner when its existing change signal fires; never discard an early arrival.
    for name in (try? BackendArrivalKeys.Disk.children(state.path)) ?? [] where name.hasSuffix("-file") {
      if let bytes = try read(name, keys: keys, maximum: CloudWire.maximumRecordPayloadBytes),
        let file = try? JSONDecoder().decode(File.self, from: bytes) {
        _ = try await place(file, parent: String(name.dropLast(5)), keys: keys)
      }
    }
    let paths = try await paths()
    let roots = try await roots().filter { (try? BackendArrivalKeys.Disk.node($0)) != .missing }
    let excludedRoots = excludedRoots + (try await credentialFiles() + ownedFiles()).map(Self.diskPath)
    // The walk, or its kept answer while nothing it rests on can have changed (`Walked`).
    let discovery = try discover(paths, roots: roots, excludedRoots: excludedRoots)
    guard discovery.waiting.isEmpty else { throw CloudFailure.unavailable }
    var records: [CloudSecretRecord] = []
    var unreadable = 0
    for location in discovery.locations where location.format != .managedKeychain {
      let local = try paths.project(location.file)
      // r12-keys-save (15 Dec 2026): a found file the safe reader refuses for good (`Disk.chunks`: more than one name on
      // disk, i.e. a hard link, or no longer a plain file, or a folder above it that cannot be opened without following a
      // link) is left out by itself. Before, it failed the whole capture at every look: on his MacBook GnuPG's two
      // hard-linked lock files kept every key file out of Cloud. The rule stays: such a file is never read or sent (a hard
      // link is the same file as one elsewhere, perhaps outside his folders). A passing failure (gone, changed while
      // read, an I/O error) still stops this capture, which is tried again as before.
      let raw: [Data]
      do { raw = try BackendArrivalKeys.Disk.chunks(local) }
      catch BackendArrivalKeys.Failure.unsafePath { unreadable += 1; continue }
      let projection = try location.format == .ssh ? Self.sshCapture(Data(raw.joined()), paths: paths) : nil
      let chunks = projection.map { value in stride(from: 0, to: max(1, value.0.count), by: 16_384).map { offset in
        Data(value.0.dropFirst(offset).prefix(16_384))
      } } ?? raw
      var info = stat()
      guard lstat(local, &info) == 0 else { throw CloudFailure.unavailable }
      var file = File(path: location.file, sha256: BackendArrivalKeys.Disk.chunksHash(chunks),
        bytes: chunks.reduce(Int64(0)) { $0 + Int64($1.count) }, count: chunks.count,
        mode: UInt16(info.st_mode & 0o700), ssh: projection?.1)
      let parent = try id(file.path, keys: keys)
      let previous = try read(parent + "-file", keys: keys, maximum: CloudWire.maximumRecordPayloadBytes)
        .map { try JSONDecoder().decode(File.self, from: $0) }
      // A known older on-disk value is not a new edit over a waiting Cloud replacement.
      if previous?.base == file.sha256, previous?.sha256 != file.sha256 { continue }
      file.base = previous?.sha256 == file.sha256 ? previous?.base : previous?.sha256
      let manifest = try BackendCloudSecretsRecords.record(sourceId, parent, domain, file)
      let previousMaximum = try read(parent + "-maximum", keys: keys).map { try JSONDecoder().decode(Int.self, from: $0) } ?? 0
      let maximum = max(previousMaximum, file.count)
      try save(try JSONEncoder().encode(maximum), slot: parent + "-maximum", keys: keys)
      try save(try JSONEncoder().encode(file), slot: parent + "-file", keys: keys)
      try save(Data([1]), slot: parent + "-seen", keys: keys)
      records.append(manifest)
      for (n, data) in chunks.enumerated() {
        let part = Part(parent: parent, sha256: file.sha256, bytes: file.bytes, n: n, count: file.count, data: data)
        try save(part.data, slot: slot(part, keys: keys), keys: keys)
        records.append(try BackendCloudSecretsRecords.record(sourceId, partID(part, keys: keys), domain, part))
      }
      // Stable material ids keep ordinary replaced-version retention. A shorter file
      // overwrites its no-longer-used tail with empty material, rather than keeping live data forever.
      for n in file.count..<maximum {
        let part = Part(parent: parent, sha256: file.sha256, bytes: file.bytes, n: n, count: file.count, data: Data(), retired: true)
        records.append(try BackendCloudSecretsRecords.record(sourceId, partID(part, keys: keys), domain, part))
      }
    }
    // One plain line when the count changes: a number only, never a name or a path.
    if unreadable != saidUnreadable {
      saidUnreadable = unreadable
      if unreadable > 0 {
        let files = unreadable == 1 ? "file cannot" : "files cannot", them = unreadable == 1 ? "it is" : "they are"
        CloudSyncDiagnostics.shared.info("key files: \(unreadable) \(files) be read safely; \(them) left out, the other key files go on")
      }
    }
    return records
  }
  private func file(_ record: CloudSecretRecord, keys: CloudSecretsStoreKeys) throws -> File {
    let value = try BackendCloudSecretsRecords.decode(File.self, record, source: sourceId, domain: domain)
    try value.path.validate()
    guard [.home, .project].contains(value.path.anchor), !value.path.segments.isEmpty,
      !BackendArrivalKeys.excludedAuthentication(value.path),
      value.bytes >= 0, value.bytes <= Int64.max - 16_383, value.count > 0, Int64(value.count) == max(1, (value.bytes + 16_383) / 16_384),
      value.sha256.count == 64, value.sha256.allSatisfy({ $0.isHexDigit }), value.mode <= 0o700,
      value.base.map({ $0.count == 64 && $0.allSatisfy(\.isHexDigit) }) ?? true,
      record.recordId == (try id(value.path, keys: keys)) else { throw CloudFailure.invalidRequest }
    return value
  }
  private func part(_ record: CloudSecretRecord, keys: CloudSecretsStoreKeys) throws -> Part {
    let value = try BackendCloudSecretsRecords.decode(Part.self, record, source: sourceId, domain: domain)
    guard value.parent.count == 64, value.parent.allSatisfy({ $0.isHexDigit }),
      value.bytes >= 0, value.bytes <= Int64.max - 16_383, value.count > 0, value.n >= 0,
      value.retired ? value.n >= value.count && value.data.isEmpty : value.n < value.count,
      Int64(value.count) == max(1, (value.bytes + 16_383) / 16_384),
      value.retired || value.data.count == Int(min(16_384, max(0, value.bytes - Int64(value.n) * 16_384))),
      value.sha256.count == 64, value.sha256.allSatisfy({ $0.isHexDigit }),
      record.recordId == partID(value, keys: keys) else { throw CloudFailure.invalidRequest }
    return value
  }
  public func validate(_ record: CloudSecretRecord) async throws {
    guard let keys else { throw CloudFailure.secretsLocked }
    if record.payload.raw["parent"].string != nil { _ = try part(record, keys: keys) }
    else { _ = try file(record, keys: keys) }
  }
  private func place(_ file: File, parent: String, keys: CloudSecretsStoreKeys, force: Bool = false) async throws -> CloudApplyStatus {
    let paths = try await paths()
    let local: String
    do { local = try paths.project(file.path) }
    catch ArrivalPathFailure.unknownRoot { return .alreadyPresent }
    let excluded = excludedRoots + (try await credentialFiles()).map(Self.diskPath)
    guard !Self.excluded(local, by: excluded) else { return .alreadyPresent }
    if !force, try read(parent + "-seen", keys: keys) != nil,
      try read(parent + "-requested", keys: keys) == nil,
      try BackendArrivalKeys.Disk.node(local) == .missing { return .alreadyPresent }
    if try read(parent + "-removed", keys: keys) != nil { return .alreadyPresent }
    var chunks: [Data] = []
    for n in 0..<file.count {
      let part = Part(parent: parent, sha256: file.sha256, bytes: file.bytes, n: n, count: file.count, data: Data())
      guard let bytes = try read(slot(part, keys: keys), keys: keys) else { return .alreadyPresent }
      chunks.append(bytes)
    }
    guard chunks.reduce(Int64(0), { $0 + Int64($1.count) }) == file.bytes,
      BackendArrivalKeys.Disk.chunksHash(chunks) == file.sha256 else { throw CloudFailure.checksumMismatch }
    let projected = try Self.sshPlace(chunks, lines: file.ssh, paths: paths)
    var replacing: String?
    if let base = file.base, try BackendArrivalKeys.Disk.node(local) == .file {
      let current = try BackendArrivalKeys.Disk.chunks(local)
      let normalized = try file.ssh == nil ? current : [Self.sshCapture(Data(current.joined()), paths: paths).0]
      if BackendArrivalKeys.Disk.chunksHash(normalized) == base { replacing = BackendArrivalKeys.Disk.chunksHash(current) }
    }
    try check(keys)
    // A file this owner writes is found by the next capture's own walk (the kept answer is dropped). Every capture
    // passes here for each file it knows; one already in place writes nothing and keeps the answer.
    let outcome: BackendArrivalKeys.Outcome
    do {
      outcome = try BackendArrivalKeys.Disk.addChunks(projected, to: local,
        sha256: BackendArrivalKeys.Disk.chunksHash(projected), mode: file.mode, replacing: replacing)
    } catch { walked = nil; throw error }
    if outcome == .applied { walked = nil }
    if outcome != .keptVersion {
      try save(Data([1]), slot: parent + "-seen", keys: keys)
      try? FileManager.default.removeItem(at: state.appendingPathComponent(parent + "-requested"))
    }
    return outcome == .applied ? .applied : outcome == .alreadyPresent ? .alreadyPresent : .keptBoth
  }
  private func retainPart(_ record: CloudSecretRecord) throws -> CloudApplyStatus {
    guard let keys else { throw CloudFailure.secretsLocked }
    let part = try part(record, keys: keys)
    try save(part.data, slot: slot(part, keys: keys), keys: keys)
    return .alreadyPresent
  }
  public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
    guard let keys else { throw CloudFailure.secretsLocked }
    if record.payload.raw["parent"].string != nil {
      let part = try part(record, keys: keys)
      try requireWriter()
      try save(part.data, slot: slot(part, keys: keys), keys: keys)
      if part.retired { return .alreadyPresent }
      if let bytes = try read(part.parent + "-file", keys: keys, maximum: CloudWire.maximumRecordPayloadBytes),
        let file = try? JSONDecoder().decode(File.self, from: bytes), file.sha256 == part.sha256 {
        let result = try await place(file, parent: part.parent, keys: keys)
        if result == .keptBoth { return .keptBoth }
      }
      return .alreadyPresent
    }
    let file = try file(record, keys: keys)
    try requireWriter()
    try save(try JSONEncoder().encode(file), slot: record.recordId + "-file", keys: keys)
    // Only the saved-item owner calls the manifest merge, after its delete/Bring back decision.
    if let local = try? await paths().project(file.path), try BackendArrivalKeys.Disk.node(local) == .missing {
      try save(Data([1]), slot: record.recordId + "-requested", keys: keys)
    }
    try? FileManager.default.removeItem(at: state.appendingPathComponent(record.recordId + "-removed"))
    return try await place(file, parent: record.recordId, keys: keys, force: true)
  }
  public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
    guard let keys else { return false }
    if record.payload.raw["parent"].string != nil {
      let part = try part(record, keys: keys)
      return try read(slot(part, keys: keys), keys: keys) == part.data
    }
    let file = try file(record, keys: keys)
    if outcome == .applied {
      let paths = try await paths(), actual = try BackendArrivalKeys.Disk.chunks(paths.project(file.path))
      let normalized = try file.ssh == nil ? actual : [Self.sshCapture(Data(actual.joined()), paths: paths).0]
      return BackendArrivalKeys.Disk.chunksHash(normalized) == file.sha256
    }
    guard let saved = try read(record.recordId + "-file", keys: keys, maximum: CloudWire.maximumRecordPayloadBytes) else { return false }
    return try JSONDecoder().decode(File.self, from: saved) == file
  }
  public func locallyMissing(_ record: CloudSecretRecord) async throws -> Bool {
    guard let keys else { throw CloudFailure.secretsLocked }
    let file = try file(record, keys: keys)
    guard try read(record.recordId + "-seen", keys: keys) != nil else { return false }
    do { return try await BackendArrivalKeys.Disk.node(paths().project(file.path)) == .missing }
    catch ArrivalPathFailure.unknownRoot { return false }
  }
  public func localPath(recordID: String) async throws -> String? {
    guard let keys, let bytes = try read(recordID + "-file", keys: keys, maximum: CloudWire.maximumRecordPayloadBytes) else { return nil }
    let file = try JSONDecoder().decode(File.self, from: bytes)
    return try await paths().project(file.path)
  }
  private static func sshCapture(_ bytes: Data, paths: BackendArrivalPaths) throws -> (Data, [SSHLine]) {
    guard let text = String(data: bytes, encoding: .utf8) else { throw CloudFailure.invalidRequest }
    var lines = text.components(separatedBy: "\n"), fields: [SSHLine] = []
    let names: Set<String> = ["identityfile", "include", "userknownhostsfile", "globalknownhostsfile", "certificatefile", "controlpath", "identityagent"]
    for (index, line) in lines.enumerated() {
      let words = try BackendArrivalSSH.words(line)
      guard let name = words.first, names.contains(name.lowercased()), words.count > 1,
        !words.dropFirst().contains(where: { $0.lowercased() == "none" || $0 == "SSH_AUTH_SOCK" || $0.hasPrefix("%") || $0.hasPrefix("$") }) else { continue }
      let references = try words.dropFirst().map { word -> SSHLine.Reference in
        let components = word.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let glob = components.firstIndex { $0.contains(where: { "*?[%$".contains($0) }) }
        let prefix = glob.map { components.prefix($0).joined(separator: "/") } ?? word
        let suffix = glob.map { "/" + components.suffix(from: $0).joined(separator: "/") } ?? ""
        let path = try BackendArrivalSSH.referencedPath(prefix.isEmpty ? "." : prefix, paths: paths,
          relativeTo: BackendArrivalSSH.includeBase(paths))
        return .init(path: path, suffix: suffix)
      }
      fields.append(.init(line: index, directive: name, references: references))
      lines[index] = name + " " + references.map { "\"" + $0.path.template + $0.suffix + "\"" }.joined(separator: " ")
    }
    return (Data(lines.joined(separator: "\n").utf8), fields)
  }
  private static func sshPlace(_ chunks: [Data], lines fields: [SSHLine]?, paths: BackendArrivalPaths) throws -> [Data] {
    guard let fields else { return chunks }
    guard let text = String(data: Data(chunks.joined()), encoding: .utf8) else { throw CloudFailure.invalidRequest }
    var lines = text.components(separatedBy: "\n")
    for field in fields {
      guard lines.indices.contains(field.line), !field.references.isEmpty,
        ["identityfile", "include", "userknownhostsfile", "globalknownhostsfile", "certificatefile", "controlpath", "identityagent"].contains(field.directive.lowercased())
      else { throw CloudFailure.invalidRequest }
      let values = try field.references.map { reference in
        guard !reference.suffix.contains(".."), !reference.suffix.contains(where: { "\n\r\0\"".contains($0) }) else { throw CloudFailure.invalidRequest }
        return "\"" + (try paths.project(reference.path)).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + reference.suffix + "\""
      }
      lines[field.line] = field.directive + " " + values.joined(separator: " ")
    }
    return [Data(lines.joined(separator: "\n").utf8)]
  }
  public func remove(_ record: CloudSecretRecord) async throws -> Bool {
    guard let keys else { throw CloudFailure.secretsLocked }
    if record.payload.raw["parent"].string != nil {
      let part = try part(record, keys: keys)
      try save(Data([1]), slot: part.parent + "-removed", keys: keys)
      return true
    }
    let file = try file(record, keys: keys), paths = try await paths()
    let local = try paths.project(file.path)
    try check(keys)
    walked = nil   // a file this owner removes leaves the kept answer too
    if try BackendArrivalKeys.Disk.node(local) != .missing {
      let actual = try BackendArrivalKeys.Disk.chunks(local)
      let normalized = try file.ssh == nil ? actual : [Self.sshCapture(Data(actual.joined()), paths: paths).0]
      guard BackendArrivalKeys.Disk.chunksHash(normalized) == file.sha256 else { return false }
      let result = try BackendProjectSecretFilesStore.unlinkExactly(URL(fileURLWithPath: local).deletingLastPathComponent(),
        URL(fileURLWithPath: local).lastPathComponent, expected: Data(actual.joined()), maximum: actual.reduce(0) { $0 + $1.count })
      guard result != .kept else { return false }
    }
    try save(Data([1]), slot: record.recordId + "-removed", keys: keys)
    return true
  }
  public nonisolated func deleteRuleStore(stateRoot: URL, gate: @escaping @Sendable () async -> Bool,
    serviceClock: @escaping @Sendable () async -> Int64?, vanished: BackendCloudKeysVanished? = nil) -> BackendProjectSecretFilesSavedDeleteOwner {
    BackendProjectSecretFilesSavedDeleteOwner(store: self, stateRoot: stateRoot, gate: gate,
      name: { record in
        let file = try? BackendCloudSecretsRecords.decode(File.self, record, source: "key-files", domain: .project)
        return file?.path.segments.last ?? "Key file"
      }, remove: { try await self.remove($0) }, serviceClock: serviceClock, vanished: vanished,
      hasAuxiliaryMaterial: true, auxiliaryParent: { $0.payload.raw["parent"].string },
      retainAuxiliary: { try await self.retainPart($0) }, locallyMissing: { try await self.locallyMissing($0) })
  }
}
