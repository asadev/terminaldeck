import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// One file is one saved item. Protected range records are attachment material for that
/// item, not separate delete/Bin objects. The existing logical adapter carries both.
public actor BackendCloudLooseKeyFiles: CloudSecretsRepeatingStore, CloudSecretsKeyedStore, CloudSecretsChangeMarking {
  public nonisolated static let looseSourceId = "key-files"
  public nonisolated let sourceId: String
  public nonisolated let inventoryRow: String
  public nonisolated let domain: CloudSecretsDomain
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
    /// fix9 C25: the bytes carry this Mac's home folder as a mark (git and gh settings name it), put back as the
    /// receiving Mac's own home folder when placed.
    var home: Bool? = nil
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
  /// Memory at rest (31 Dec): the pieces this store seals one by one, for whoever keeps its records without their bytes.
  nonisolated let keptParts: BackendCloudKeptParts
  private var texts: BackendCloudKeptTexts?
  private let requireWriter: @Sendable () throws -> Void
  private let excludedRoots: [String]
  private let credentialFiles: @Sendable () async throws -> [String]
  private let deckFiles: Set<String>
  private let preparePath: @Sendable (PortablePath) async throws -> Void
  private let explicitFiles: @Sendable () async throws -> [String]
  private let captureGate: @Sendable () async -> Bool
  /// fix9 join (C46): a record of a path this store no longer holds is never placed (it stays a record only), so a
  /// stale sealed copy can never take the place of the file that now travels on the plain path.
  private let placeable: @Sendable (PortablePath) -> Bool
  private let ownedFiles: @Sendable () async throws -> [String]
  private var keys: CloudSecretsStoreKeys?
  private let now: @Sendable () -> Int64
  public init(stateRoot: URL, paths: @escaping @Sendable () async throws -> BackendArrivalPaths,
    roots: @escaping @Sendable () async throws -> [String],
    sourceId: String = BackendCloudLooseKeyFiles.looseSourceId, inventoryRow: String = "I25", domain: CloudSecretsDomain = .project,
    deckFiles: Set<String> = [],
    preparePath: @escaping @Sendable (PortablePath) async throws -> Void = { _ in },
    explicitFiles: @escaping @Sendable () async throws -> [String] = { [] },
    captureGate: @escaping @Sendable () async -> Bool = { true }, excluding: [URL] = [],
    placeable: @escaping @Sendable (PortablePath) -> Bool = { _ in true },
    credentialFiles: @escaping @Sendable () async throws -> [String] = { [] },
    ownedFiles: @escaping @Sendable () async throws -> [String] = { [] },
    requireWriter: @escaping @Sendable () throws -> Void,
    now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
    let directoryNames = BackendArrivalDirectoryNames()
    self.paths = {
      let current = try await paths()
      return current.reusingDirectoryNames(directoryNames)
    }
    self.sourceId = sourceId; self.inventoryRow = inventoryRow; self.domain = domain
    self.deckFiles = deckFiles
    self.preparePath = preparePath
    self.explicitFiles = explicitFiles; self.captureGate = captureGate; self.placeable = placeable
    self.roots = roots
    self.stateRoot = stateRoot.appendingPathComponent("loose-key-parts", isDirectory: true)
    self.state = self.stateRoot
    self.keptParts = BackendCloudKeptParts(root: self.stateRoot)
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
  /// What the answers rest on besides the disk. d24 (24 Dec): the left-out list comes partly from a dictionary, so the same
  /// places came in another order by themselves; compared as a list, each time threw everything learned away and the whole
  /// walk (45 s of processor) began again. The same places are the same inputs, whatever their order.
  struct Inputs: Equatable, Sendable {
    let roots: [String], excluded: [String]
    /// Each named place and its folder (one folder under two names is refused by `BackendArrivalPaths`).
    let anchors: [Anchor]
    struct Anchor: Hashable, Sendable { let name: String, place: String }
    init(roots: [String], anchors: [Anchor], excluded: [String]) {
      self.roots = Set(roots).sorted(); self.excluded = Set(excluded).sorted()
      self.anchors = anchors.sorted { ($0.place, $0.name) < ($1.place, $1.name) }
    }
    /// What of `held` (learned under `old`) still holds under these inputs: a place that came or went changes only the
    /// folder that lists it and what lies below it; a folder to look in decides only whether it is visited.
    func keeps(_ held: [String: BackendArrivalKeys.Folders.Held], from old: Inputs) -> [String: BackendArrivalKeys.Folders.Held] {
      let gone = Set(anchors).symmetricDifference(old.anchors).map { BackendCloudLooseKeyFiles.diskPath($0.place) }
        + Set(excluded).symmetricDifference(old.excluded)
      if gone.isEmpty { return held }
      let listing = Set(gone.map { ($0 as NSString).deletingLastPathComponent })
      return held.filter { local, _ in
        let place = BackendCloudLooseKeyFiles.diskPath(local)
        return !listing.contains(place) && !BackendCloudLooseKeyFiles.within(place, gone)
      }
    }
  }
  struct Walked: Sendable {
    let inputs: Inputs
    /// The last walk that judged every name (`folders`).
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
  /// d24 perf: what the walks learned of each folder, good for the same inputs and at most `walkLongest` after the last
  /// walk that judged every name (`BackendArrivalKeys.Folders`): that whole walk stays as the safety net, once an hour.
  private var folders: (inputs: Inputs, wholeAt: Int64, held: [String: BackendArrivalKeys.Folders.Held])?
  /// Tests: how many times the folders were walked, and in how many folders the last walk judged the names.
  private(set) var walks = 0
  private(set) var foldersJudged = 0
  func forgetWalkForTests() { walked = nil }
  /// The count of names that cannot travel last written to the log (it is written again only when it changes).
  private var saidUnportable = 0
  /// The count of found files the safe reader refuses (another user's file with more names, or a folder above that cannot be opened safely), last
  /// written to the log.
  private var saidUnreadable = 0
  /// 31 Dec: names of key files that are a link, as the walks found them (a folder that did not change is not judged again,
  /// so they are kept until the next whole walk). `everything` looks behind each one at every capture.
  private var linkNames: Set<PortablePath> = []
  /// Of those, the ones with no file of his behind them (gone, a folder, another user's). Said in the log when it changes.
  private(set) var linksPassedOver = 0

  private func discover(_ paths: BackendArrivalPaths, roots given: [String], excludedRoots leftOut: [String]) throws -> BackendArrivalKeys.Discovery {
    let anchors = paths.anchors.map { anchor in
      Inputs.Anchor(name: [anchor.identity.anchor.rawValue, anchor.identity.projectId ?? "", anchor.identity.rootId ?? ""].joined(separator: "\u{0}"),
        place: anchor.localPath)
    }
    let inputs = Inputs(roots: given, anchors: anchors, excluded: leftOut)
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
    let disk = BackendArrivalKeys.Disk.Walk(), reads = Reads(), outside = Outside(inputs.excluded), links = Links()
    var known: (wholeAt: Int64, held: [String: BackendArrivalKeys.Folders.Held])?
    if let last = folders, at >= last.wholeAt, at - last.wholeAt < Self.walkLongest {
      known = (last.wholeAt, inputs.keeps(last.held, from: last.inputs))
    }
    let memory = BackendArrivalKeys.Folders(disk: disk, last: known?.held ?? [:], settledBefore: started - 2)
    // Found with one listing per folder; every file found is projected again with the plain `paths` before it is read.
    let walking = try paths.forOneWalk()
    var ports = BackendArrivalKeys.DiscoveryPorts(paths: walking, node: { try disk.node($0) }, children: { try disk.children($0) }, configuration: { found in
        let local: String
        do { local = try paths.project(paths.export(found)) } catch { reads.unknown(); throw error }
        let bytes: Data
        do { bytes = try BackendArrivalKeys.Disk.readShared(local) } catch { reads.add(local, ""); throw error }
        reads.add(local, BackendArrivalKeys.Disk.hash(bytes))
        guard let text = String(data: bytes, encoding: .utf8) else { return bytes }
        let lines = text.components(separatedBy: "\n").filter { line in
          guard let words = try? BackendArrivalSSH.words(line) else { return false }
          guard let name = words.first?.lowercased(), ["identityfile", "include"].contains(name) else { return true }
          // Runtime SSH tokens are portable expressions. Files beneath the declared roots
          // are already walked; do not turn an unexpanded expression into a missing file.
          return !words.dropFirst().contains { $0.contains("%") || $0.contains("$") }
        }
        return Data(lines.joined(separator: "\n").utf8)
      }, excluded: { path in
        guard let local = try? walking.project(path) else {
          if BackendArrivalKeys.namesKeyFile(path), let name = path.segments.last,
            let folder = try? PortablePath(anchor: path.anchor, projectId: path.projectId, rootId: path.rootId, segments: Array(path.segments.dropLast())),
            let place = try? walking.project(folder), (try? BackendArrivalKeys.Disk.node(place + "/" + name)) == .symbolicLink { links.add(path) }
          return true
        }
        return outside.contains(local)
      }, folders: memory)
    ports.passesOverOddLines = true
    let discovery = Self.withoutCheckoutCopies(try BackendArrivalW3Keys.discovery(roots: inputs.roots, ports: ports),
      local: { try? walking.project($0) })
    folders = (inputs, known?.wholeAt ?? at, memory.learned)
    foldersJudged = memory.judged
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
    linkNames = known == nil ? links.names : linkNames.union(links.names)
    walked = Walked(inputs: inputs, at: known?.wholeAt ?? at, checkedAt: at, discovery: discovery, found: places, configurations: configurations.read,
      listed: record.listed, asked: record.asked, vouched: record.whole && configurations.whole && !changing)
    return discovery
  }
  /// 26 Dec (118 "key files" were the test keys of our own repository, once per worktree): a file git itself tracks in a
  /// linked worktree, unchanged since git wrote it there, is left out when this same walk also found it in the main
  /// checkout with the same bytes. Tracked alone proves no copy: a key staged or committed only in the worktree, one of a
  /// bare repository, or one whose main checkout is outside his folders is the only one that can go to Cloud, and stays.
  /// So does a key file he put into a worktree or changed there, and everything in an ordinary checkout.
  nonisolated static func withoutCheckoutCopies(_ found: BackendArrivalKeys.Discovery,
    local: (PortablePath) -> String?) -> BackendArrivalKeys.Discovery {
    var checkouts: [String: String?] = [:]   // folder -> the linked worktree it is in
    func worktree(_ folder: String) -> String? {
      if let held = checkouts[folder] { return held }
      var answer: String?
      if folder != "/", !folder.isEmpty {
        var info = stat()
        if lstat(folder + "/.git", &info) == 0 { answer = info.st_mode & S_IFMT == S_IFREG ? folder : nil }
        else { answer = worktree((folder as NSString).deletingLastPathComponent) }
      }
      checkouts[folder] = .some(answer)
      return answer
    }
    var asked: [String: Set<String>] = [:]   // worktree -> its files, by their path in it
    var places: [PortablePath: (worktree: String, local: String)] = [:]
    for location in found.locations {
      guard let place = local(location.file), let tree = worktree((place as NSString).deletingLastPathComponent) else { continue }
      places[location.file] = (tree, place)
      asked[tree, default: []].insert(String(place.dropFirst(tree.count + 1)))
    }
    let copies = asked.reduce(into: [String: BackendGitWorktreeIndex]()) { $0[$1.key] = BackendGitWorktreeIndex(worktree: $1.key, among: $1.value) }
    guard !copies.isEmpty else { return found }
    // What the walk found outside the linked worktrees, as the disk names it; only names that are asked about.
    let names = Set(asked.values.joined().map { ($0 as NSString).lastPathComponent })
    let elsewhere = Set(found.locations.compactMap { location -> String? in
      guard places[location.file] == nil, let place = local(location.file), names.contains((place as NSString).lastPathComponent) else { return nil }
      return diskPath(place)
    })
    let kept = found.locations.filter { location in
      guard let place = places[location.file], let index = copies[place.worktree], index.holdsUnchanged(place.local) else { return true }
      let original = diskPath(index.main + place.local.dropFirst(place.worktree.count))
      guard elsewhere.contains(original), let bytes = try? BackendArrivalKeys.Disk.readShared(original),
        let copy = try? BackendArrivalKeys.Disk.readShared(place.local) else { return true }
      return copy != bytes
    }
    guard kept.count != found.locations.count else { return found }
    return .init(locations: kept, waiting: found.waiting, excluded: found.excluded + found.locations.count - kept.count,
      unportable: found.unportable)
  }
  /// The few things the last answer rests on besides its folders, looked at one by one.
  private nonisolated static func stillHolds(_ last: Walked) -> Bool {
    last.found.allSatisfy { (try? BackendArrivalKeys.Disk.node($0)) == .file }
      && last.configurations.allSatisfy { ((try? BackendArrivalKeys.Disk.readShared($0.key)).map(BackendArrivalKeys.Disk.hash) ?? "") == $0.value }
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
  private final class Links: @unchecked Sendable {
    private let lock = NSLock()
    private var found: Set<PortablePath> = []
    var names: Set<PortablePath> { lock.withLock { found } }
    func add(_ path: PortablePath) { lock.withLock { _ = found.insert(path) } }
  }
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

  // MARK: A key file that is a link (31 Dec 2026)

  /// `local`: the link itself. `real`: the file it leads to.
  struct Linked: Equatable, Sendable { let local: String, real: String }
  enum LinkLook: Equatable { case notALink, nothingBehind, file(Linked) }
  /// Before, a key file that is a link (a dotfiles manager's, or a key kept in another folder) never went to the Cloud. Now
  /// the file behind it travels under the link's name, when it is a plain file of this very user and in none of the places
  /// that are left out. Only the last name may be a link; a folder above it that is one is not entered, as before.
  nonisolated static func linkLook(_ path: PortablePath, _ paths: BackendArrivalPaths, excluded: [String]) -> LinkLook {
    guard let name = path.segments.last, !BackendArrivalKeys.excludedAuthentication(path),
      let folder = try? PortablePath(anchor: path.anchor, projectId: path.projectId, rootId: path.rootId, segments: Array(path.segments.dropLast())),
      let place = try? paths.project(folder) else { return .notALink }
    let local = place + "/" + name
    guard (try? BackendArrivalKeys.Disk.node(local)) == .symbolicLink, !Self.excluded(local, by: excluded) else { return .notALink }
    guard let real = fileBehind(link: local), !within(real, excluded),
      let parts = try? PortablePath(anchor: .home, segments: real.split(separator: "/").map(String.init)),
      !BackendArrivalKeys.excludedAuthentication(parts) else { return .nothingBehind }
    return .file(.init(local: local, real: real))
  }
  nonisolated static func fileBehind(link: String) -> String? {
    guard let resolved = realpath(link, nil) else { return nil }
    defer { free(resolved) }
    var info = stat()
    guard lstat(resolved, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else { return nil }
    return String(cString: resolved)
  }
  /// The place of one file: itself, or the file behind the link that has its name.
  private nonisolated static func place(of path: PortablePath, _ paths: BackendArrivalPaths, excluded: [String]) throws -> Linked {
    do { let local = try paths.project(path); return .init(local: local, real: local) }
    catch ArrivalPathFailure.unsafeParent {
      guard case .file(let found) = linkLook(path, paths, excluded: excluded) else { throw ArrivalPathFailure.unsafeParent }
      return found
    }
  }
  private func leftOut() async throws -> [String] { excludedRoots + (try await credentialFiles()).map(Self.diskPath) }
  /// The files behind the links of this walk. One file is one saved item: a link to a file that is saved from its own place,
  /// or by another link already, is not sent a second time.
  private func behindLinks(_ names: Set<PortablePath>, _ paths: BackendArrivalPaths, excluded: [String], saved: [String]) -> [PortablePath: Linked] {
    var found: [PortablePath: Linked] = [:], nothing = 0
    if !names.isEmpty {
      var taken = Set(saved.map(Self.diskPath))
      for path in names.sorted(by: { ($0.segments.count, $0.template) < ($1.segments.count, $1.template) }) {
        switch Self.linkLook(path, paths, excluded: excluded) {
        case .notALink: linkNames.remove(path)
        case .nothingBehind: nothing += 1
        case .file(let linked): if taken.insert(linked.real).inserted { found[path] = linked }
        }
      }
    }
    if nothing != linksPassedOver {
      linksPassedOver = nothing
      if nothing > 0 {
        CloudSyncDiagnostics.shared.info("key files: \(nothing) here \(nothing == 1 ? "is a link" : "are links") with no file of yours behind \(nothing == 1 ? "it" : "them"), not sent; the other key files go on")
      }
    }
    return found
  }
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
  // MARK: A file that did not move is not read again (s67, 28 Dec 2026)

  /// How a file is on this disk: its own number, size, rights and both times. Any write, rename or change of rights moves it.
  struct Stamp: Equatable, Sendable {
    let device: Int64, inode: UInt64, size: Int64, mode: UInt32, links: UInt64
    let modified: Int, modifiedNanos: Int, changed: Int, changedNanos: Int
    init(_ info: stat) {
      device = Int64(info.st_dev); inode = UInt64(info.st_ino); size = Int64(info.st_size)
      mode = UInt32(info.st_mode); links = UInt64(info.st_nlink)
      modified = Int(info.st_mtimespec.tv_sec); modifiedNanos = Int(info.st_mtimespec.tv_nsec)
      changed = Int(info.st_ctimespec.tv_sec); changedNanos = Int(info.st_ctimespec.tv_nsec)
    }
    static func now(_ path: String) -> Stamp? {
      var info = stat()
      return lstat(path, &info) == 0 ? Stamp(info) : nil
    }
    /// A disk that keeps whole seconds cannot tell two writes within one of them: a file so fresh is read once more.
    func tells(at seconds: Double) -> Bool {
      modifiedNanos != 0 || changedNanos != 0 || Double(max(modified, changed)) < seconds - 2
    }
  }
  /// What the last whole capture found in one file: its own record, and what names its parts. The parts' bytes are lent back
  /// by whoever keeps the records (`capture(kept:)`), never held a second time here.
  private struct Settled: Sendable {
    let stamp: Stamp
    let parent: String
    let manifest: CloudSecretRecord
    let sha256: String
    let bytes: Int64
    let count: Int
    let maximum: Int
    /// The file's own record and all its parts, or nil when one of them is not there as it was.
    func records(_ kept: [String: CloudSecretRecord]) -> [CloudSecretRecord]? {
      var result = [manifest]
      result.reserveCapacity(maximum + 1)
      for n in 0..<max(maximum, count) {
        guard let part = kept[parent + "/part/" + String(n)], part.sourceId == manifest.sourceId, part.domain == manifest.domain else { return nil }
        let raw = part.payload.raw
        guard raw["parent"].string == parent, raw["sha256"].string == sha256, raw["n"].number == Double(n),
          raw["count"].number == Double(count), raw["bytes"].number == Double(bytes), raw["retired"].bool == (n >= count),
          part.kept.map({ $0.texts.has($0.slot) }) ?? true else { return nil }   // its sealed piece went away: read the file again
        result.append(part)
      }
      return result
    }
  }
  private var settled: [PortablePath: Settled] = [:]
  /// What `settled` was learned under: the named places, and since when (once a day everything is read and kept again: that
  /// also repairs the rights of the kept copies, as every capture did before).
  private var settledFor: (places: [Inputs.Anchor], since: Int64)?
  nonisolated static let settledLongest: Int64 = 86_400_000
  /// Files something was done with (an arrival, a Bring back, a removal) since the last whole capture: read again.
  private var touched: Set<String> = []
  /// This store's own folder as it was last looked at, and how often it had moved by then. What a whole capture itself
  /// wrote there is no move: counted as one, every change on the disk had everything read twice.
  private var ownSeen: Stamp?
  private var ownMoves = 0
  /// Tests: files read and sealed copies written by captures so far.
  private(set) var filesRead = 0
  private(set) var copiesSaved = 0
  /// Where each named file lies in his folders, worked out once for the same places (thousands of them at every look).
  private var exported: (places: [Inputs.Anchor], paths: [String: PortablePath])?

  private nonisolated static func places(_ paths: BackendArrivalPaths) -> [Inputs.Anchor] {
    paths.anchors.map { anchor in
      Inputs.Anchor(name: [anchor.identity.anchor.rawValue, anchor.identity.projectId ?? "", anchor.identity.rootId ?? ""].joined(separator: "\u{0}"),
        place: anchor.localPath)
    }.sorted { ($0.place, $0.name) < ($1.place, $1.name) }
  }
  private func export(_ files: [String], _ paths: BackendArrivalPaths) throws -> [PortablePath] {
    try paths.checkCurrent()
    let places = Self.places(paths)
    let known = exported?.places == places ? exported?.paths ?? [:] : [:]
    let own = Set(paths.anchors.map(\.identity))
    var learned: [String: PortablePath] = [:]
    learned.reserveCapacity(files.count)
    let found = try files.map { file -> PortablePath in
      if let path = known[file] { learned[file] = path; return path }
      let path = try paths.export(file)
      // Only a place of these very anchors is remembered; one the catalogue named is asked for again.
      if let anchor = try? PortablePath(anchor: path.anchor, projectId: path.projectId, rootId: path.rootId, segments: []), own.contains(anchor) {
        learned[file] = path
      }
      return path
    }
    exported = (places, learned)
    return found
  }
  /// The store's own folder now; a move that no whole capture made itself is counted.
  private func ownFolder() -> Bool {
    guard let now = Stamp.now(state.path) else { return false }
    if now != ownSeen { ownMoves += 1; ownSeen = now }
    return true
  }
  private func forgetSettled() { settled = [:]; settledFor = nil; touched = []; behind = [:] }
  /// Arrivals the last whole capture could not place (a folder above is a link, a plain file ...), by record id. Nothing in
  /// this store moves when that place is free again, so the change mark stayed the same and the arrival waited for the
  /// daily whole look. The mark now names each one whose place can be used again (`changeMark`). In memory only: the first
  /// capture after a start is whole and tries them all.
  private var behind: [String: PortablePath] = [:]

  public func use(keys: CloudSecretsStoreKeys?) {
    if keys.map(Self.token) != self.keys.map(Self.token) { forgetSettled() }
    self.keys = keys
    texts = keys.map(keptParts.texts)
    if let keys { state = stateRoot.appendingPathComponent(keys.shared(Data("loose-file-account".utf8)), isDirectory: true) }
  }
  private nonisolated static func token(_ keys: CloudSecretsStoreKeys) -> String {
    String(keys.epoch) + keys.shared(Data("loose-file-account".utf8)) + keys.local.withUnsafeBytes { CloudSecretsCrypto.hash(Data($0)) }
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
  /// True: the sealed copy there was opened and holds just these bytes, so it was left as it is.
  @discardableResult
  private func save(_ bytes: Data, slot: String, keys: CloudSecretsStoreKeys) throws -> Bool {
    try check(keys)
    var there = false
    let encrypted = try AES.GCM.seal(bytes, using: keys.local)
    guard let combined = encrypted.combined else { throw CloudFailure.checksumMismatch }
    copiesSaved += 1
    try BackendProjectSecretFilesStore.writePrivate(combined, to: state.appendingPathComponent(slot), root: state, keepingExisting: { current in
      there = (try? AES.GCM.open(AES.GCM.SealedBox(combined: current), using: keys.local)) == bytes
      return there
    })
    return there
  }
  /// fix9 C29: where the files are, asked once and used again for 2 s within one capture or one absence check. A capture
  /// asked for it once per known file (thousands of engine round trips for the folder list); the delete owner's per-file
  /// absence check did the same. Every capture and every arrival asks afresh.
  private var heldPaths: (at: Int64, value: BackendArrivalPaths)?
  private func currentPaths() async throws -> BackendArrivalPaths {
    let at = now()
    if let held = heldPaths, at >= held.at, at - held.at < 2_000 { return held.value }
    let value = try await paths()
    heldPaths = (now(), value)
    return value
  }
  /// n4: the same file always as the same bytes. A plain JSONEncoder writes the keys in another order each time, so
  /// "an unchanged value keeps its bytes" never held here: every capture wrote every known file's note again (1,335 of
  /// them, each forced to the disk twice, in 15 minutes on his Mac). Older notes are read as before, written once more.
  static func stored(_ file: File) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(file)
  }
  private func exists(_ slot: String) -> Bool {
    FileManager.default.fileExists(atPath: state.appendingPathComponent(slot).path)
  }
  /// fix9 C25/C26: "-mine" holds the hash of the bytes this Mac last had in step with the Cloud (captured here or placed
  /// here); "-arrival" marks a value from another Mac that waits to be placed. A value this Mac captured itself is never
  /// written back over the disk, and a different file of this Mac never claims to replace another Mac's value.
  private func mine(_ parent: String, keys: CloudSecretsStoreKeys) throws -> String? {
    try read(parent + "-mine", keys: keys).map { String(decoding: $0, as: UTF8.self) }
  }
  private func setMine(_ parent: String, _ sha: String, keys: CloudSecretsStoreKeys) throws {
    if try mine(parent, keys: keys) != sha { try save(Data(sha.utf8), slot: parent + "-mine", keys: keys) }
  }
  private func read(_ slot: String, keys: CloudSecretsStoreKeys, maximum: Int = 32 * 1024) throws -> Data? {
    guard let encrypted = try BackendAccountFiles.boundedRead(state.appendingPathComponent(slot), maximum: maximum) else { return nil }
    return try AES.GCM.open(AES.GCM.SealedBox(combined: encrypted), using: keys.local)
  }
  private func slot(_ part: Part, keys: CloudSecretsStoreKeys) -> String {
    keys.shared(Data((part.parent + "/" + part.sha256).utf8)) + "-" + String(part.n)
  }
  /// Every key file of this Mac a whole capture reads.
  /// `linked`: the ones that are a link, with the file behind each.
  private func everything(_ paths: BackendArrivalPaths) async throws
    -> (locations: [BackendArrivalKeys.Location], leftOut: [String], linked: [PortablePath: Linked]) {
    // s71: a key place of his home folder that is itself a link (~/.aws of a dotfiles manager) is never entered, and it
    // holds nothing else back. One that is a key file (~/.netrc) is looked at with the other links.
    var roots: [String] = [], links: Set<PortablePath> = []
    for root in try await self.roots() {
      switch try? BackendArrivalKeys.Disk.node(root) {
      case .some(.missing): break
      case .some(.symbolicLink): if let path = try? paths.export(root), BackendArrivalKeys.namesKeyFile(path) { links.insert(path) }
      default: roots.append(root)
      }
    }
    let excluded = excludedRoots + (try await credentialFiles() + ownedFiles()).map(Self.diskPath)
    let discovery = try discover(paths, roots: roots, excludedRoots: excluded)
    guard discovery.waiting.isEmpty else { throw CloudFailure.unavailable }
    let named = try await explicitFiles()
    let explicit = try export(named, paths).map { BackendArrivalKeys.Location(file: $0, format: .bytes) }
    // Of the named files only the settings right in his home folder (~/.gitconfig) are named although they are a link.
    let settings = explicit.map(\.file).filter { $0.anchor == .home }
    let linked = behindLinks(links.union(linkNames).union(settings), paths, excluded: excluded, saved: walked?.found ?? [])
    let given = Set(settings)
    let behind = linked.keys.filter { !given.contains($0) }.sorted { $0.template < $1.template }
      .compactMap { BackendArrivalKeys.location(naming: $0) }
    return (discovery.locations + explicit + behind, excluded, linked)
  }
  /// n4 [c7edc9768a7f]: his Mac knows 11,000 key files (67,000 kept parts); one capture reads and hashes every file found
  /// and opens its kept parts, every 10 minutes, to find nothing. The mark is what that capture rests on: the same list of
  /// files from the same walk, how each file is on disk (its own number, size, rights and both times: any write moves
  /// them), where the named and the left-out places are, and this store's own folder (an arrival, a Bring back or a
  /// removal moves its times; what a whole capture wrote there itself is not counted, s67).
  public func changeMark() async throws -> String? {
    guard await captureGate(), keys != nil else { return nil }
    heldPaths = nil
    let paths = try await currentPaths()
    let (locations, leftOut, linked) = try await everything(paths)
    let walking = try paths.forOneWalk()   // each folder is looked at once for all its files
    guard ownFolder() else { return nil }
    var hash = SHA256()
    func add(_ text: String) { hash.update(data: Data((text + "\n").utf8)) }
    func add(_ info: stat) {
      let place = "\(info.st_dev) \(info.st_ino) \(info.st_size) \(info.st_mode) \(info.st_nlink)"
      let times = "\(info.st_mtimespec.tv_sec) \(info.st_mtimespec.tv_nsec) \(info.st_ctimespec.tv_sec) \(info.st_ctimespec.tv_nsec)"
      add(place + " " + times)
    }
    add(state.path); add(String(ownMoves))
    let named: [String] = paths.anchors.map { anchor in
      let project: String = anchor.identity.projectId ?? "", root: String = anchor.identity.rootId ?? ""
      return [anchor.identity.anchor.rawValue, project, root, anchor.localPath].joined(separator: "\u{0}")
    }
    for place in named.sorted() { add(place) }
    for place in Set(leftOut).sorted() { add(place) }
    for (parent, path) in behind.sorted(by: { $0.key < $1.key }) {
      if let local = try? paths.project(path), let node = try? BackendArrivalKeys.Disk.node(local), [.missing, .file].contains(node) { add(parent) }
    }
    for location in locations where location.format != .managedKeychain {
      let local = try linked[location.file]?.real ?? walking.project(location.file)
      var info = stat()
      guard lstat(local, &info) == 0 else { return nil }
      add(local + "\u{0}" + String(describing: location.format)); add(info)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
  }
  /// s65: the AI apps write, replace and remove their own work files all day; one that went away between the list and its
  /// reading ("Failure 3" in the log) threw away the whole capture of private AI work, and every next look read it all again.
  /// It is read once more; a file that is really not there is left out (nil), as the list of a moment later leaves it out.
  /// Any other failure stops the capture as before. Key files keep their old rule: every passing failure stops it.
  private func chunks(_ local: String) throws -> [Data]? {
    do { return try BackendArrivalKeys.Disk.chunks(local) }
    catch let error as BackendArrivalKeys.Failure where sourceId != Self.looseSourceId && (error == .io || error == .changed || error == .missing) {
      if (try? BackendArrivalKeys.Disk.node(local)) == .missing { return nil }
      return try BackendArrivalKeys.Disk.chunks(local)
    }
  }
  public func capture() async throws -> [CloudSecretRecord] { try await capture(only: nil) }
  public func capture(recordIds: Set<String>) async throws -> [CloudSecretRecord] { try await capture(only: recordIds) }
  /// s67 (28 Dec; one core for 40 s, several times an hour): the AI apps write one of their own files every few minutes, and
  /// each time all 5,800 files were read, encoded and sealed again. Now a file that is on the disk exactly as at the last
  /// whole capture, and that nothing here touched since, is answered with the records of then (`Settled`). A new, changed,
  /// replaced or removed file, an arrival and a Bring back go the whole way at this same look, as before.
  public func capture(kept: [String: CloudSecretRecord]) async throws -> [CloudSecretRecord] { try await capture(only: nil, kept: kept) }
  private func capture(only recordIds: Set<String>?, kept: [String: CloudSecretRecord] = [:]) async throws -> [CloudSecretRecord] {
    guard await captureGate() else { throw BackendCloudFilesWaiting() }
    guard let keys else { throw CloudFailure.secretsLocked }
    heldPaths = nil   // a project registered since the last ask is seen by this capture
    // Project registration can follow protected download. Revisit retained files through
    // the same owner when its existing change signal fires; never discard an early arrival.
    let names = recordIds == nil ? ((try? BackendArrivalKeys.Disk.children(state.path)) ?? []) : [], listed = Set(names)
    if recordIds == nil { behind = [:] }
    for name in names where name.hasSuffix("-file") {
      // fix9 C26/C29: only an arrival still waiting, one never placed here, or a Bring back is placed; a value this Mac
      // captured itself is already on its disk (or was removed by hand there) and is never written back.
      let parent = String(name.dropLast(5))
      guard listed.contains(parent + "-arrival") || !listed.contains(parent + "-seen") || listed.contains(parent + "-restore-requested") else { continue }
      if let bytes = try read(name, keys: keys, maximum: CloudWire.maximumRecordPayloadBytes),
        let file = try? JSONDecoder().decode(File.self, from: bytes) {
        // s71: a place that cannot be used now keeps this one waiting, never the other files.
        do { _ = try await place(file, parent: parent, keys: keys) }
        catch where Self.cannotLook(error) { behind[parent] = file.path; continue }
      }
    }
    let paths = try await currentPaths()
    let locations: [BackendArrivalKeys.Location]
    var linked: [PortablePath: Linked] = [:]
    if let recordIds {
      // Read just the imported files. A missing SSH reference, a locked unrelated folder, or a
      // not-yet-created key folder must never refuse read-back of a different, verified record.
      var found: [BackendArrivalKeys.Location] = []
      let excluded = try await leftOut()
      for parent in Set(recordIds.map { $0.components(separatedBy: "/part/")[0] }).sorted() {
        guard parent.count == 64, parent.allSatisfy({ $0.isHexDigit }),
          let saved = try read(parent + "-file", keys: keys, maximum: CloudWire.maximumRecordPayloadBytes) else { continue }
        let value = try JSONDecoder().decode(File.self, from: saved)
        _ = try file(BackendCloudSecretsRecords.record(sourceId, parent, domain, value), keys: keys)
        do {
          let place = try Self.place(of: value.path, paths, excluded: excluded)
          guard !Self.excluded(place.local, by: excluded), try BackendArrivalKeys.Disk.node(place.real) == .file else { continue }
          if place.local != place.real { linked[value.path] = place }
        } catch where Self.cannotLook(error) { continue }
        found.append(.init(file: value.path, format: value.ssh == nil ? .bytes : .ssh))
      }
      locations = found
    } else {
      let all = try await everything(paths)
      locations = all.locations; linked = all.linked
    }
    var records: [CloudSecretRecord] = []
    var unreadable = 0, gone = 0
    // s67: from here to the end nothing else runs in this store.
    let walking = try recordIds == nil ? paths.forOneWalk() : paths
    let places = Self.places(paths), at = now()
    var found: [PortablePath: Settled] = [:]
    if recordIds == nil {
      _ = ownFolder()
      let holds = settledFor.map { $0.places == places && at >= $0.since && at - $0.since < Self.settledLongest } ?? false
      if !holds { settled = [:]; settledFor = (places, at) }
      found.reserveCapacity(settled.count)
    }
    for location in locations where location.format != .managedKeychain {
      if recordIds == nil, location.format == .bytes, let last = settled[location.file], !touched.contains(last.parent),
        listed.contains(last.parent + "-file"), !listed.contains(last.parent + "-arrival"),
        try Stamp.now(linked[location.file]?.real ?? walking.project(location.file)) == last.stamp, let same = last.records(kept) {
        records += same
        found[location.file] = last
        continue
      }
      let local = try linked[location.file]?.real ?? paths.project(location.file)
      let before = Stamp.now(local), asked = Date().timeIntervalSince1970
      filesRead += 1
      // r12-keys-save (15 Dec 2026): a found file the safe reader refuses for good (`Disk.chunks`: another user's file with
      // more than one name, or no longer a plain file, or a folder above it that cannot be opened without following a
      // link) is left out by itself. Before, it failed the whole capture at every look. His own file with a second name (a
      // backup program's) is read (31 Dec). A passing failure (gone, changed while read, an I/O error) still stops this
      // capture, which is tried again as before.
      let raw: [Data]
      do {
        guard let read = try chunks(local) else { gone += 1; continue }
        raw = read
      } catch BackendArrivalKeys.Failure.unsafePath { unreadable += 1; continue }
      let projection = location.format == .ssh ? try Self.sshCapture(Data(raw.joined()), paths: paths) : nil
      let homeMapped = projection == nil && Self.mapsHome(location.file)
      let chunks = projection.map { value in stride(from: 0, to: max(1, value.0.count), by: 16_384).map { offset in
        Data(value.0.dropFirst(offset).prefix(16_384))
      } } ?? (homeMapped ? Self.homeCapture(raw, paths: paths) : raw)
      var info = stat()
      guard lstat(local, &info) == 0 else {
        if errno == ENOENT, sourceId != Self.looseSourceId { gone += 1; continue }
        throw CloudFailure.unavailable
      }
      var file = File(path: location.file, sha256: BackendArrivalKeys.Disk.chunksHash(chunks),
        bytes: chunks.reduce(Int64(0)) { $0 + Int64($1.count) }, count: chunks.count,
        mode: UInt16(info.st_mode & 0o700), ssh: projection?.1)
      if homeMapped { file.home = true }
      let parent = try id(file.path, keys: keys)
      let previous = try read(parent + "-file", keys: keys, maximum: CloudWire.maximumRecordPayloadBytes)
        .map { try JSONDecoder().decode(File.self, from: $0) }
      let own = try mine(parent, keys: keys), waiting = exists(parent + "-arrival")
      // A known older on-disk value is not a new edit over a waiting Cloud replacement. fix9 C26: only an arrival that
      // still waits makes it so (or, for a file known before "-mine" was kept, the old reading); a value this Mac goes
      // back to by itself is a new version.
      if previous?.base == file.sha256, previous?.sha256 != file.sha256, waiting || own == nil { continue }
      if previous?.sha256 == file.sha256 { file.base = previous?.base }
      else if let own {
        // fix9 C25: the file descends from what this Mac last had, never from another Mac's value it kept beside its
        // own; a file of this Mac that never took that value is sent as its own first copy (no base), so it replaces nothing.
        file.base = own == file.sha256 ? nil : own
      } else { file.base = previous?.sha256 }
      let manifest = try BackendCloudSecretsRecords.record(sourceId, parent, domain, file)
      let previousMaximum = try read(parent + "-maximum", keys: keys).map { try JSONDecoder().decode(Int.self, from: $0) } ?? 0
      let maximum = max(previousMaximum, file.count)
      // Every capture saves again: an unchanged value keeps its bytes, and the save still repairs private permissions.
      try save(try JSONEncoder().encode(maximum), slot: parent + "-maximum", keys: keys)
      try save(try Self.stored(file), slot: parent + "-file", keys: keys)
      try save(Data([1]), slot: parent + "-seen", keys: keys)
      try setMine(parent, file.sha256, keys: keys)
      if waiting, previous?.sha256 != file.sha256 { try? FileManager.default.removeItem(at: state.appendingPathComponent(parent + "-arrival")) }
      records.append(manifest)
      for (n, data) in chunks.enumerated() {
        let part = Part(parent: parent, sha256: file.sha256, bytes: file.bytes, n: n, count: file.count, data: data)
        let there = try save(part.data, slot: slot(part, keys: keys), keys: keys)
        let made = try BackendCloudSecretsRecords.record(sourceId, partID(part, keys: keys), domain, part)
        // Its bytes lie sealed in a file of their own now: they are not kept in memory as well.
        records.append(texts.map { BackendCloudKeptParts.light(made, keys: keys, texts: $0, readBack: there) } ?? made)
      }
      // Stable material ids keep ordinary replaced-version retention. A shorter file
      // overwrites its no-longer-used tail with empty material, rather than keeping live data forever.
      for n in file.count..<maximum {
        let part = Part(parent: parent, sha256: file.sha256, bytes: file.bytes, n: n, count: file.count, data: Data(), retired: true)
        records.append(try BackendCloudSecretsRecords.record(sourceId, partID(part, keys: keys), domain, part))
      }
      // Settled only when it was the same just before and just after it was read. SSH settings and files that name his home
      // folder rest on more than their own bytes: a handful, read at every capture as before.
      if recordIds == nil, location.format == .bytes, !homeMapped, let before, before == Stamp(info), before.tells(at: asked) {
        found[location.file] = Settled(stamp: before, parent: parent, manifest: manifest, sha256: file.sha256, bytes: file.bytes,
          count: file.count, maximum: maximum)
      }
    }
    if recordIds == nil {
      settled = found; touched = []
      ownSeen = Stamp.now(state.path)
    }
    // One plain line when the count changes: a number only, never a name or a path.
    if gone > 0 { CloudSyncDiagnostics.shared.info("private AI work: \(gone) went away while being read, left out; the rest goes on") }
    if recordIds == nil, unreadable != saidUnreadable {
      saidUnreadable = unreadable
      if unreadable > 0 {
        let files = unreadable == 1 ? "file cannot" : "files cannot", them = unreadable == 1 ? "it is" : "they are"
        CloudSyncDiagnostics.shared.info("key files: \(unreadable) \(files) be read safely; \(them) left out, the other key files go on")
      }
    }
    return recordIds.map { ids in records.filter { ids.contains($0.recordId) } } ?? records
  }
  private func file(_ record: CloudSecretRecord, keys: CloudSecretsStoreKeys) throws -> File {
    let value = try BackendCloudSecretsRecords.decode(File.self, record, source: sourceId, domain: domain)
    try value.path.validate()
    let anchored = [.home, .project].contains(value.path.anchor)
      || value.path.anchor == .deck && deckFiles.contains(value.path.segments.joined(separator: "/"))
    guard anchored, !value.path.segments.isEmpty,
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
    touched.insert(parent)
    let settled = { try? FileManager.default.removeItem(at: self.state.appendingPathComponent(parent + "-arrival")) }
    guard placeable(file.path) else { settled(); return .alreadyPresent }
    try await preparePath(file.path)
    let paths = try await currentPaths()
    let local: String
    do { local = try paths.project(file.path) }
    catch ArrivalPathFailure.unknownRoot { return .alreadyPresent }
    // Where the name is a link, the file behind it takes the new value and the link stays.
    catch ArrivalPathFailure.unsafeParent { local = try await Self.place(of: file.path, paths, excluded: leftOut()).real }
    let excluded = try await leftOut()
    guard !Self.excluded(local, by: excluded) else { return .alreadyPresent }
    if !force, try read(parent + "-seen", keys: keys) != nil,
      try read(parent + "-restore-requested", keys: keys) == nil,
      try BackendArrivalKeys.Disk.node(local) == .missing { settled(); return .alreadyPresent }
    if try read(parent + "-removed", keys: keys) != nil { settled(); return .alreadyPresent }
    var chunks: [Data] = []
    for n in 0..<file.count {
      let part = Part(parent: parent, sha256: file.sha256, bytes: file.bytes, n: n, count: file.count, data: Data())
      guard let bytes = try read(slot(part, keys: keys), keys: keys) else { return .alreadyPresent }
      chunks.append(bytes)
    }
    guard chunks.reduce(Int64(0), { $0 + Int64($1.count) }) == file.bytes,
      BackendArrivalKeys.Disk.chunksHash(chunks) == file.sha256 else { throw CloudFailure.checksumMismatch }
    let projected = try file.home == true ? Self.homePlace(chunks, paths: paths) : Self.sshPlace(chunks, lines: file.ssh, paths: paths)
    var replacing: String?
    if let base = file.base, try BackendArrivalKeys.Disk.node(local) == .file {
      let current = try BackendArrivalKeys.Disk.chunks(local)
      if BackendArrivalKeys.Disk.chunksHash(try Self.normalized(current, file, paths: paths)) == base { replacing = BackendArrivalKeys.Disk.chunksHash(current) }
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
      try? FileManager.default.removeItem(at: state.appendingPathComponent(parent + "-restore-requested"))
      try setMine(parent, file.sha256, keys: keys)
    } else if try BackendArrivalKeys.Disk.node(local) == .file {
      // fix9 C25: kept beside this Mac's different file: that file is this Mac's own (a joining Mac too), so what it
      // sends next is its own first copy and never claims to replace the value it kept beside.
      try setMine(parent, BackendArrivalKeys.Disk.chunksHash(try Self.normalized(BackendArrivalKeys.Disk.chunks(local), file, paths: paths)), keys: keys)
    }
    // Placed, already there, or kept beside this Mac's different file: nothing waits any more.
    settled()
    return outcome == .applied ? .applied : outcome == .alreadyPresent ? .alreadyPresent : .keptBoth
  }
  private func retainPart(_ record: CloudSecretRecord) throws -> CloudApplyStatus {
    guard let keys else { throw CloudFailure.secretsLocked }
    let part = try part(record, keys: keys)
    touched.insert(part.parent)
    try save(part.data, slot: slot(part, keys: keys), keys: keys)
    return .alreadyPresent
  }
  public func merge(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
    try await merge(record, restoring: false)
  }
  private func restore(_ record: CloudSecretRecord) async throws -> CloudApplyStatus {
    try await merge(record, restoring: true)
  }
  private func merge(_ record: CloudSecretRecord, restoring: Bool) async throws -> CloudApplyStatus {
    guard let keys else { throw CloudFailure.secretsLocked }
    heldPaths = nil
    if record.payload.raw["parent"].string != nil {
      let part = try part(record, keys: keys)
      touched.insert(part.parent)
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
    touched.insert(record.recordId)
    try requireWriter()
    try save(try Self.stored(file), slot: record.recordId + "-file", keys: keys)
    try save(Data([1]), slot: record.recordId + "-arrival", keys: keys)
    // Only an explicit Bring back can request placement over a known local absence.
    // Ordinary manifests and late parts keep the existing missing-file guard.
    if restoring {
      if let local = try? await currentPaths().project(file.path), try BackendArrivalKeys.Disk.node(local) == .missing {
        try save(Data([1]), slot: record.recordId + "-restore-requested", keys: keys)
      }
      try? FileManager.default.removeItem(at: state.appendingPathComponent(record.recordId + "-removed"))
    }
    return try await place(file, parent: record.recordId, keys: keys, force: restoring)
  }
  public func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) async throws -> Bool {
    guard let keys else { return false }
    if record.payload.raw["parent"].string != nil {
      let part = try part(record, keys: keys)
      return try read(slot(part, keys: keys), keys: keys) == part.data
    }
    let file = try file(record, keys: keys)
    if outcome == .applied {
      let paths = try await currentPaths(), excluded = try await leftOut()
      let actual = try BackendArrivalKeys.Disk.chunks(Self.place(of: file.path, paths, excluded: excluded).real)
      return BackendArrivalKeys.Disk.chunksHash(try Self.normalized(actual, file, paths: paths)) == file.sha256
    }
    guard let saved = try read(record.recordId + "-file", keys: keys, maximum: CloudWire.maximumRecordPayloadBytes) else { return false }
    return try JSONDecoder().decode(File.self, from: saved) == file
  }
  public func locallyMissing(_ record: CloudSecretRecord) async throws -> Bool {
    guard let keys else { throw CloudFailure.secretsLocked }
    let file = try file(record, keys: keys)
    guard try read(record.recordId + "-seen", keys: keys) != nil else { return false }
    do { return try await BackendArrivalKeys.Disk.node(currentPaths().project(file.path)) == .missing }
    catch where Self.cannotLook(error) { return false }
  }
  /// One Show press. Only the sealed descriptor is opened; no capture or whole-file inventory is made.
  /// The text is read from its actual place on this Mac, through the owner's normal path fence.
  public func revealText(recordId: String) async throws -> String? {
    guard let keys else { throw CloudFailure.secretsLocked }
    guard recordId.count == 64, recordId.allSatisfy({ $0.isHexDigit }) else { throw CloudFailure.invalidRequest }
    guard let saved = try read(recordId + "-file", keys: keys, maximum: CloudWire.maximumRecordPayloadBytes) else { return nil }
    let descriptor = try JSONDecoder().decode(File.self, from: saved)
    let record = try BackendCloudSecretsRecords.record(sourceId, recordId, domain, descriptor)
    let file = try file(record, keys: keys)
    let paths = try await currentPaths(), excluded = try await leftOut()
    let location: Linked
    do { location = try Self.place(of: file.path, paths, excluded: excluded) }
    catch ArrivalPathFailure.unknownRoot { return nil }
    guard !Self.excluded(location.local, by: excluded), !Self.excluded(location.real, by: excluded) else { throw CloudFailure.invalidRequest }
    guard try BackendArrivalKeys.Disk.node(location.real) != .missing else { return nil }
    let data = Data(try BackendArrivalKeys.Disk.chunks(location.real).joined())
    try check(keys) // The account/key must still be the one that authorised the Show press.
    guard !data.contains(0), let text = String(data: data, encoding: .utf8) else { throw RevealFailure.notText }
    return text
  }
  public enum RevealFailure: Error { case notText }
  /// s71 (28 Dec 2026): the place of ONE known file cannot be looked at on this Mac: its project is not here, or a folder
  /// above it is now a link, a plain file, or a name that differs only in capitals. Nobody can say that the file is gone,
  /// so nothing is marked, and it says nothing about the others. Before, a folder replaced by a link on 26 Dec 13:57
  /// ("ArrivalPathFailure 3") stopped the saving of every key file of this Mac until now.
  private nonisolated static func cannotLook(_ error: any Error) -> Bool {
    if let path = error as? ArrivalPathFailure { return [.unknownRoot, .unsafeParent, .invalidPath].contains(path) }
    if let key = error as? BackendArrivalKeys.Failure { return key == .unsafePath }
    // Foundation's words for "a folder above it is a plain file now"; any other failed reading stops the look as before.
    let below = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
    return below?.domain == NSPOSIXErrorDomain && below?.code == Int(ENOTDIR)
  }
  /// fix12 leave-out (24 Dec): the saved files (record ids, the parent of each part) that counted only because
  /// a git checkout's folder name holds a key word (`BackendArrivalKeys.countsOnlyByCheckoutWord`). Their queued records
  /// leave the send queue once; nothing is deleted here or in Cloud. A file whose own name or extension is a key file stays.
  public func checkoutOnlyRecords() async throws -> Set<String> {
    guard let keys else { throw CloudFailure.secretsLocked }
    let paths = try await currentPaths()
    var found = Set<String>()
    for name in (try? BackendArrivalKeys.Disk.children(state.path)) ?? [] where name.hasSuffix("-file") {
      let parent = String(name.dropLast(5))
      guard parent.count == 64, parent.allSatisfy({ $0.isHexDigit }),
        let bytes = try? read(name, keys: keys, maximum: CloudWire.maximumRecordPayloadBytes),
        let file = try? JSONDecoder().decode(File.self, from: bytes),
        let base = paths.anchors.first(where: { $0.identity.anchor == file.path.anchor && $0.identity.projectId == file.path.projectId
          && $0.identity.rootId == file.path.rootId })?.localPath else { continue }
      if BackendArrivalKeys.countsOnlyByCheckoutWord(file.path, base: base) { found.insert(parent) }
    }
    return found
  }
  public func localPath(recordID: String) async throws -> String? {
    guard let keys, let bytes = try read(recordID + "-file", keys: keys, maximum: CloudWire.maximumRecordPayloadBytes) else { return nil }
    let file = try JSONDecoder().decode(File.self, from: bytes)
    return try await Self.place(of: file.path, currentPaths(), excluded: leftOut()).local
  }
  /// The bytes on this disk as they are compared with a saved value (SSH references and the home folder as marks).
  private static func normalized(_ actual: [Data], _ file: File, paths: BackendArrivalPaths) throws -> [Data] {
    if file.ssh != nil, let projection = try sshCapture(Data(actual.joined()), paths: paths) { return [projection.0] }
    if file.home == true { return homeCapture(actual, paths: paths) }
    return actual
  }
  /// fix9 C25: ~/.gitconfig and gh's config.yml name this Mac's home folder (credential helpers, include paths); sent
  /// as they are, the other Mac's git called a helper under a home folder it does not have.
  nonisolated static let homeMark = "{{TERMINAL_DECK_HOME}}"
  nonisolated static func mapsHome(_ path: PortablePath) -> Bool {
    path.anchor == .home && [[".gitconfig"], [".config", "gh", "config.yml"]].contains(path.segments)
  }
  private static func homeFolder(_ paths: BackendArrivalPaths) -> String? {
    guard let home = paths.anchors.first(where: { $0.identity.anchor == .home && $0.identity.segments.isEmpty })?.localPath,
      home.count > 1 else { return nil }
    return home.hasSuffix("/") ? String(home.dropLast()) : home
  }
  nonisolated static func homeCapture(_ raw: [Data], home: String?) -> [Data] {
    guard let home, let text = String(data: Data(raw.joined()), encoding: .utf8),
      let pattern = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: home) + #"(?=[/"'\s;:]|$)"#, options: [.anchorsMatchLines]) else { return raw }
    let mapped = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
      withTemplate: NSRegularExpression.escapedTemplate(for: homeMark))
    let bytes = Data(mapped.utf8)
    return stride(from: 0, to: max(1, bytes.count), by: 16_384).map { Data(bytes.dropFirst($0).prefix(16_384)) }
  }
  private static func homeCapture(_ raw: [Data], paths: BackendArrivalPaths) -> [Data] { homeCapture(raw, home: homeFolder(paths)) }
  nonisolated static func homePlace(_ chunks: [Data], home: String?) throws -> [Data] {
    guard let text = String(data: Data(chunks.joined()), encoding: .utf8) else { return chunks }
    guard text.contains(homeMark) else { return [Data(chunks.joined())] }
    guard let home else { throw CloudFailure.unavailable }
    return [Data(text.replacingOccurrences(of: homeMark, with: home).utf8)]
  }
  private static func homePlace(_ chunks: [Data], paths: BackendArrivalPaths) throws -> [Data] { try homePlace(chunks, home: homeFolder(paths)) }
  /// The settings with his own places named portably. Nil: this is no text, so it travels as the bytes it is.
  /// 26 Dec: whatever is odd about ONE line (a place outside his folders, an open quote, "~someone/", a name that cannot
  /// travel) leaves that line as it is written. Before, each such line kept every key file out of Cloud.
  static func sshCapture(_ bytes: Data, paths: BackendArrivalPaths) throws -> (Data, [SSHLine])? {
    guard let text = String(data: bytes, encoding: .utf8) else { return nil }
    try paths.checkCurrent()   // not a matter of one line: asked first, and it stops the capture as before
    let base = try BackendArrivalSSH.includeBase(paths)
    var lines = text.components(separatedBy: "\n"), fields: [SSHLine] = []
    let names: Set<String> = ["identityfile", "include", "userknownhostsfile", "globalknownhostsfile", "certificatefile", "controlpath", "identityagent"]
    for (index, line) in lines.enumerated() {
      guard let words = try? BackendArrivalSSH.words(line), let name = words.first, names.contains(name.lowercased()), words.count > 1,
        !words.dropFirst().contains(where: { $0.lowercased() == "none" || $0 == "SSH_AUTH_SOCK" || $0.hasPrefix("%") || $0.hasPrefix("$") }) else { continue }
      let references: [SSHLine.Reference]
      do { references = try words.dropFirst().map { word -> SSHLine.Reference in
        let components = word.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let glob = components.firstIndex { $0.contains(where: { "*?[%$".contains($0) }) }
        let prefix = glob.map { components.prefix($0).joined(separator: "/") } ?? word
        let suffix = glob.map { "/" + components.suffix(from: $0).joined(separator: "/") } ?? ""
        let path = try BackendArrivalSSH.referencedPath(prefix.isEmpty ? "." : prefix, paths: paths,
          relativeTo: base)
        return .init(path: path, suffix: suffix)
      } }
      // 25 Dec (his Mac mini, 18:39): Colima wrote its SSH settings anew with "UserKnownHostsFile /dev/null", and the one
      // line kept ALL his key files out of Cloud and off his phones. A place outside his folders is the same on every Mac:
      // the line travels as it is written.
      catch { continue }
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
      touched.insert(part.parent)
      try save(Data([1]), slot: part.parent + "-removed", keys: keys)
      return true
    }
    let file = try file(record, keys: keys), paths = try await currentPaths()
    let place = try Self.place(of: file.path, paths, excluded: try await leftOut()), local = place.local
    try check(keys)
    touched.insert(record.recordId)
    walked = nil   // a file this owner removes leaves the kept answer too
    if try BackendArrivalKeys.Disk.node(local) != .missing {
      let actual = try BackendArrivalKeys.Disk.chunks(place.real)
      guard BackendArrivalKeys.Disk.chunksHash(try Self.normalized(actual, file, paths: paths)) == file.sha256 else { return false }
      if place.real != local {
        // Only the link goes: the file behind it lies in a place that was never the Cloud's to clear.
        guard Self.fileBehind(link: local) == place.real, unlink(local) == 0 else { return false }
        try save(Data([1]), slot: record.recordId + "-removed", keys: keys)
        return true
      }
      let result = try BackendProjectSecretFilesStore.unlinkExactly(URL(fileURLWithPath: local).deletingLastPathComponent(),
        URL(fileURLWithPath: local).lastPathComponent, expected: Data(actual.joined()), maximum: actual.reduce(0) { $0 + $1.count })
      guard result != .kept else { return false }
    }
    try save(Data([1]), slot: record.recordId + "-removed", keys: keys)
    return true
  }
  /// The name a list shows for a record. s54 (26 Dec): read where it stands. This Mac keeps the choice of thousands of key
  /// files, and each look at them opened every record three times over (67 % of a core) for the last word of its path.
  /// A record was checked whole before it was kept; anything that is not a file's record is a "Key file", as before.
  static func name(_ record: CloudSecretRecord, source: String, domain: CloudSecretsDomain) -> String {
    guard record.sourceId == source, record.domain == domain.rawValue, !record.recordId.isEmpty,
      record.payload.raw["parent"].string == nil else { return "Key file" }
    return record.payload.raw["path"]["segments"].elements?.last?.string ?? "Key file"
  }
  public nonisolated func deleteRuleStore(stateRoot: URL, gate: @escaping @Sendable () async -> Bool,
    serviceClock: @escaping @Sendable () async -> Int64?, vanished: BackendCloudKeysVanished? = nil) -> BackendProjectSecretFilesSavedDeleteOwner {
    BackendProjectSecretFilesSavedDeleteOwner(store: self, stateRoot: stateRoot, gate: gate,
      name: { Self.name($0, source: self.sourceId, domain: self.domain) }, remove: { try await self.remove($0) }, restore: { try await self.restore($0) }, serviceClock: serviceClock, vanished: vanished,
      hasAuxiliaryMaterial: true, auxiliaryParent: { $0.payload.raw["parent"].string },
      retainAuxiliary: { try await self.retainPart($0) }, locallyMissing: { try await self.locallyMissing($0) })
  }
}
