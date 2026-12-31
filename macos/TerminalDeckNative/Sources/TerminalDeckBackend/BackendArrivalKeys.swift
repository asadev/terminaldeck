import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// L4c's account-bound ports are inert until L2g composes them with the existing secrets owners.
/// No default callback opens an account, starts an app, connects SSH or mutates provider settings.
public enum BackendArrivalKeys {
  public enum Category: String, Codable, Sendable { case file, sshHost, knownHost, profile, api, server, mcp, app }
  public enum Format: String, Codable, Sendable { case bytes, ssh, knownHosts, logical, managedKeychain }
  public enum Reason: String, Codable, Sendable {
    case unreadable, unsafePath, locked, sealFailed, verificationFailed, unresolvedReference, ownerUnavailable
  }
  public enum Admission: Sendable { case active, keepPublished, withheld }
  public enum LocalState: Sendable { case required, notOnThisDevice, onlyOnThisDevice, syncOff }
  public enum Failure: Error, Sendable { case invalidRecord, changed, unsafePath, io, conflict, missing }
  public struct Location: Codable, Equatable, Sendable {
    public let file: PortablePath
    public let category: Category
    public let format: Format
    public init(file: PortablePath, category: Category = .file, format: Format = .bytes) {
      self.file = file; self.category = category; self.format = format
    }
  }
  public struct Waiting: Codable, Equatable, Sendable {
    public let file: PortablePath
    public let reason: Reason
    public init(file: PortablePath, reason: Reason) { self.file = file; self.reason = reason }
  }
  public struct Discovery: Sendable {
    public let locations: [Location]
    public let waiting: [Waiting]
    public let excluded: Int
    /// 15 Dec 2026: names left out because they cannot travel as a portable path (`PortablePath.validSegment`: a part with
    /// '/', '\', ':' or NUL, or "." / ".."), with everything below them. Counted only: their names and paths are never kept.
    public var unportable = 0
    public var complete: Bool { waiting.isEmpty }
  }
  public enum Node: Equatable, Sendable { case directory, file, symbolicLink, other, missing }
  public struct DiscoveryPorts: Sendable {
    public let paths: BackendArrivalPaths
    public let node: @Sendable (String) throws -> Node
    public let children: @Sendable (String) throws -> [String]
    public let configuration: @Sendable (String) throws -> Data
    /// Exact machine identity/auth/Bin/keeper roots and current local absence/sync choices from
    /// their owners, excluded before any read. Known Cloud entries are supplied separately.
    public let excluded: @Sendable (PortablePath) -> Bool
    /// What the last walk learned of each folder; nil: every name is judged again.
    let folders: Folders?
    /// 26 Dec: an SSH settings line that cannot be followed (an open quote, a key file that is not there, a place outside
    /// his folders) is passed over by itself; the files the other lines name are still found. False: it is reported as waiting.
    var passesOverOddLines = false
    public init(paths: BackendArrivalPaths,
      node: @escaping @Sendable (String) throws -> Node = Disk.node,
      children: @escaping @Sendable (String) throws -> [String] = Disk.children,
      configuration: @escaping @Sendable (String) throws -> Data = Disk.read,
      excluded: @escaping @Sendable (PortablePath) -> Bool) {
      self.init(paths: paths, node: node, children: children, configuration: configuration, excluded: excluded, folders: nil)
    }
    init(paths: BackendArrivalPaths, node: @escaping @Sendable (String) throws -> Node,
      children: @escaping @Sendable (String) throws -> [String],
      configuration: @escaping @Sendable (String) throws -> Data,
      excluded: @escaping @Sendable (PortablePath) -> Bool, folders: Folders?) {
      self.paths = paths; self.node = node; self.children = children
      self.configuration = configuration; self.excluded = excluded; self.folders = folders
    }
  }

  /// d24 perf (24 Dec): one new file anywhere made the walk judge every name of every project again (measured: 392,000 names,
  /// 45 s of processor time, about every 10 minutes while his sessions write). What each folder held is kept here with the
  /// folder's stamp; while the stamp is the same, no name was added, removed, renamed or replaced in it, so its files are not
  /// judged again. Every folder is still visited and its stamp read, a folder below it is judged by itself, and SSH configs
  /// are read at every walk. Kept only for a folder in which every name was judged without a doubt and that stood still
  /// before it was listed. The answers depend on the walk's inputs: the owner starts an empty one when they change, and
  /// for the whole walk it still makes on its slow round.
  final class Folders: @unchecked Sendable {
    struct Held: Sendable {
      let stamp: Disk.Walk.Stamp, holdsKeys: Bool
      let folders: [String], found: [Location]
      let excluded: Int, unportable: Int
    }
    private let lock = NSLock()
    private let disk: Disk.Walk
    private let settledBefore: Double
    private let last: [String: Held]
    private var next: [String: Held] = [:]
    /// Tests: how many folders had their names judged in this walk.
    private(set) var judged = 0
    /// `last`: what the walk before learned; `settledBefore`: seconds since 1970, a folder changed after it is not kept.
    init(disk: Disk.Walk, last: [String: Held], settledBefore: Double) {
      self.disk = disk; self.last = last; self.settledBefore = settledBefore
    }
    var learned: [String: Held] { lock.withLock { next } }
    func held(_ local: String, holdsKeys: Bool) -> Held? {
      guard let held = last[local], held.holdsKeys == holdsKeys, disk.unchanged(local, since: held.stamp) else {
        lock.withLock { judged += 1 }
        return nil
      }
      lock.withLock { next[local] = held }
      return held
    }
    func learn(_ local: String, holdsKeys: Bool, folders: [String], found: [Location], excluded: Int, unportable: Int) {
      guard let stamp = disk.stamp(local), !stamp.since(settledBefore) else { return }
      lock.withLock {
        next[local] = Held(stamp: stamp, holdsKeys: holdsKeys, folders: folders, found: found, excluded: excluded, unportable: unportable)
      }
    }
  }

  private static let skipped: Set<String> = [
    "node_modules", ".git", ".build", "deriveddata", "cache", "caches", ".cache", "build", "dist",
    ".trash", "sealed-bin", "bins", "vendor", "pods", "system", "applications", "volumes"
  ]
  private static let keyFolders: Set<String> = ["credentials", "credential", "keys", "private-keys", "private_keys", ".ssh", ".gnupg"]
  private static let extensions: Set<String> = ["pem", "p8", "p12", "pfx", "jks", "key", "asc", "keychain-db"]
  private static let credentialNames: Set<String> = [".netrc", "_netrc", ".npmrc", ".pypirc", ".git-credentials", ".token", ".tokens", ".credentials"]

  /// fix9 C38: whether the key-files walk of a project folder takes this file (`relative`: below the project folder), so
  /// another owner leaves it to key-files instead of keeping a second Cloud copy of it.
  /// `root`: the project folder, so a checkout named like keys (`codeCheckout`) is judged as the walk judges it.
  static func keyFilesClaim(relative: String, root: URL? = nil) -> Bool {
    let lowered = relative.split(separator: "/").map { $0.lowercased() }
    guard lowered.last != nil, !lowered.contains(where: { skipped.contains($0) || $0.hasPrefix(".td-key-") }) else { return false }
    let names = relative.split(separator: "/").map(String.init)
    var keyFolder = false
    for index in lowered.indices.dropLast() where isKeyFolder(lowered: lowered[index]) {
      if let root, codeCheckout(lowered[index], at: root.appendingPathComponent(names[0...index].joined(separator: "/")).path) { continue }
      keyFolder = true; break
    }
    let segments = relative.split(separator: "/").map(String.init)
    guard let path = try? PortablePath(anchor: .home, segments: segments) else { return false }
    guard let found = classified(path, lowered: lowered, keyFolder: keyFolder) else { return false }
    return found.format != .managedKeychain
  }
  /// fix12 (24 Dec: a git worktree "…keys…" under his project's code/ made 9,407 source files "key files", 25,400 parts
  /// queued as secrets): a folder that is a key folder only by a word in its name and is a git checkout (it holds .git) is
  /// a code folder. Its files are judged by their own names (a .pem or .env in it is still a key file); a folder named
  /// exactly "keys", "credentials", ".ssh" ... stays a key folder whatever it holds.
  static func codeCheckout(_ lower: String, at local: String, node: (String) throws -> Node = Disk.node) -> Bool {
    guard !keyFolders.contains(lower), lower != "privatekeys" else { return false }
    return ((try? node(local + "/.git")) ?? .missing) != .missing
  }
  /// fix12 leave-out: a saved key file (`path`, below `base`) that counted ONLY because a folder above it holds a key
  /// word, where that folder is a git checkout (on disk now), and that is no key file by its own name or extension.
  static func countsOnlyByCheckoutWord(_ path: PortablePath, base: String, node: (String) throws -> Node = Disk.node) -> Bool {
    let names = path.segments, lowered = names.map { $0.lowercased() }
    guard let last = lowered.last, !lowered.contains(where: { skipped.contains($0) || $0.hasPrefix(".td-key-") }) else { return false }
    var counted = false, stillKey = false, checkout = false
    for index in lowered.indices.dropLast() where isKeyFolder(lowered: lowered[index]) {
      counted = true
      if codeCheckout(lowered[index], at: base + "/" + names[0...index].joined(separator: "/"), node: node) { checkout = true; continue }
      stillKey = true; break
    }
    guard counted, checkout, !stillKey else { return false }
    return classified(path, lowered: lowered, keyFolder: isKeyFolder(lowered: last)) == nil
  }
  /// `lower`: one name, lowercased.
  private static func isKeyFolder(lowered lower: String) -> Bool {
    let words = lower.split(whereSeparator: { " ._-".contains($0) }).map(String.init)
    if keyFolders.contains(lower) || lower == "privatekeys" { return true }
    // 26 Dec (143 logs and lists of our own tests in "r14-keys-evidence" folders): a folder of evidence or fixtures ABOUT
    // keys is not a folder of keys. What is a key file by its own name or extension in it still is one.
    if !Set(words).isDisjoint(with: ["evidence", "fixture", "fixtures"]) { return false }
    return words.contains("credentials") || words.contains("credential")
      || words.contains("keys")
  }

  /// Narrow exclusions: safe standalone static/access/session credentials are still portable.
  /// Additional provider-owned rotating stores and machine identities come from the owner port.
  public static func excludedAuthentication(_ path: PortablePath) -> Bool {
    let parts = path.segments.map { $0.lowercased() }
    return excludedAuthentication(parts: parts, joined: "/" + parts.joined(separator: "/"))
  }
  private static let authenticationPlaces: [(place: String, below: String)] = ["/.codex/auth.json", "/.claude/.credentials.json",
    "/.gemini/oauth_creds.json", "/.gemini/google_accounts.json", "/.aws/sso/cache", "/.config/gcloud/credentials.db",
    "/.config/gcloud/access_tokens.db", "/.azure/msal_token_cache"].map { ($0, $0 + "/") }
  /// `parts`: the path's parts lowercased; `joined`: "/" and those parts joined with "/".
  private static func excludedAuthentication(parts: [String], joined: String) -> Bool {
    authenticationPlaces.contains { joined == $0.place || joined.hasPrefix($0.below) }
      || parts.contains("device-identity") || parts.contains("refresh-tokens")
      || (parts.contains(".codex") && parts.last == "auth.json")
      || (parts.contains(".claude") && parts.last == ".credentials.json")
      || (parts.contains(".gemini") && ["oauth_creds.json", "google_accounts.json"].contains(parts.last ?? ""))
  }

  /// Whether a file of this name in this place counts as a key file.
  static func namesKeyFile(_ path: PortablePath) -> Bool {
    location(naming: path) != nil
  }
  /// The same with how it is read (SSH settings go line by line).
  static func location(naming path: PortablePath) -> Location? {
    let lowered = path.segments.map { $0.lowercased() }
    return classified(path, lowered: lowered, keyFolder: lowered.dropLast().contains(where: { isKeyFolder(lowered: $0) }))
  }
  /// `lowered`: the path's parts lowercased.
  private static func classified(_ path: PortablePath, lowered: [String], keyFolder: Bool) -> Location? {
    let name = lowered.last ?? ""
    let suffix = name.split(separator: ".").last.map(String.init) ?? ""
    if lowered.contains(".ssh") {
      if name == "config" || name.hasSuffix(".conf") { return Location(file: path, category: .sshHost, format: .ssh) }
      if name == "known_hosts" || name.hasPrefix("known_hosts.") { return Location(file: path, category: .knownHost, format: .knownHosts) }
    }
    if suffix == "keychain-db" { return Location(file: path, format: .managedKeychain) }
    // GnuPG's own locks are no keys (two names of one file; they were left out as such until 31 Dec).
    if name.hasPrefix(".#lk") || (lowered.contains(".gnupg") && suffix == "lock") { return nil }
    if keyFolder || extensions.contains(suffix) || credentialNames.contains(name)
      || name.hasPrefix(".env") || name.hasSuffix(".token") || name.hasPrefix("id_ed25519") || name.hasPrefix("id_rsa")
      || Array(lowered.suffix(2)) == [".aws", "credentials"]
      || Array(lowered.suffix(2)) == [".kube", "config"] {
      return Location(file: path)
    }
    return nil
  }
  /// 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): what the walk knows of a folder it entered, handed to the names below it.
  private struct Above { let segments: [String]; let lowered: [String]; let joined: String }

  /// Hints are file-use/settings references from existing project/session/server/MCP/signing owners,
  /// not a user declaration. The receiver uses the resulting sealed PortablePaths, never a home scan.
  /// Only metadata is read by the walk; content reads below are restricted to classified SSH configs.
  public static func discoverLocations(ports: DiscoveryPorts, references: [String] = []) throws -> Discovery {
    guard let home = ports.paths.anchors.first(where: { $0.identity.anchor == .home }) else { throw Failure.unsafePath }
    var found: [PortablePath: Location] = [:], waiting: [Waiting] = [], excluded = 0
    var visited: Set<String> = [], configurationQueue: [Location] = []
    var unportable = 0
    func omit(_ path: PortablePath) -> Bool {
      excludedAuthentication(path) || ports.excluded(path) || path.segments.contains(where: {
        skipped.contains($0.lowercased()) || $0.hasPrefix(".td-key-")
      })
    }
    /// What the walk of one name came to, for the folder that holds it (`Folders`). `.doubt`: that folder is judged again.
    enum Came { case folder, found(Location), nothing, excluded, doubt }
    @discardableResult
    func walk(_ local: String, inherited: Bool, explicit: Bool, above: Above? = nil) -> Came {
      do {
        let path = try ports.paths.export(local)
        // 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): a name in a folder this walk entered is judged by its own name; the folder's
        // parts already passed these checks and `inherited` already holds whether one of them is a key folder. Before,
        // every part of every path was lowercased again at every name. Same answers: anything else is judged whole.
        let lowered: [String], joined: String, own: Bool
        if let above, let name = path.segments.last, path.segments.count == above.segments.count + 1,
          path.segments.dropLast().elementsEqual(above.segments) {
          let lower = name.lowercased()
          lowered = above.lowered + [lower]
          joined = (above.lowered.isEmpty ? "" : above.joined) + "/" + lower
          own = true
        } else {
          lowered = path.segments.map { $0.lowercased() }
          joined = "/" + lowered.joined(separator: "/")
          own = false
        }
        let skippedPart = own
          ? skipped.contains(lowered[lowered.count - 1]) || path.segments[path.segments.count - 1].hasPrefix(".td-key-")
          : zip(path.segments, lowered).contains { skipped.contains($0.1) || $0.0.hasPrefix(".td-key-") }
        if excludedAuthentication(parts: lowered, joined: joined) || ports.excluded(path) || skippedPart { excluded += 1; return .excluded }
        guard visited.insert(local).inserted || explicit else { return .doubt }
        // Projection checks every parent; no metadata or bytes are followed through a link.
        _ = try ports.paths.project(path)
        let keyFolder = inherited || (own ? isKeyFolder(lowered: lowered[lowered.count - 1]) : lowered.contains(where: { isKeyFolder(lowered: $0) }))
        switch try ports.node(local) {
        case .directory:
          // fix12: a checkout named like keys does not make what it holds key files (`codeCheckout`).
          let holdsKeys = keyFolder && (inherited || !own || !Self.codeCheckout(lowered[lowered.count - 1], at: local, node: ports.node))
          // Home Library is OS/runtime state. Keychains are classified for their logical owner;
          // explicit owner references may still name credentials under Application Support.
          if path.anchor == .home, path.segments == ["Library"], !explicit {
            let keychains = local + "/Keychains"
            if try ports.node(keychains) == .directory { walk(keychains, inherited: false, explicit: false) }
            return .doubt
          }
          let here = Above(segments: path.segments, lowered: lowered, joined: joined)
          if let held = ports.folders?.held(local, holdsKeys: holdsKeys) {
            excluded += held.excluded; unportable += held.unportable
            for location in held.found {
              visited.insert(local + "/" + (location.file.segments.last ?? ""))
              found[location.file] = location
              if location.format == .ssh { configurationQueue.append(location) }
            }
            for name in held.folders { walk(local + "/" + name, inherited: holdsKeys, explicit: false, above: here) }
            return .folder
          }
          var folders: [String] = [], files: [Location] = [], left = 0, cannotTravel = 0, sure = true
          for name in try ports.children(local).sorted() {
            // 15 Dec 2026 (r12-keys-names): a name that cannot travel is left out by itself, with everything below it.
            // Before, it refused its whole folder (the names after it were never looked at) and, through `waiting`, the
            // whole key-file source on every walk: on his MacBook two files in one project folder kept every key file out of
            // Cloud. The rule stays: such a name never becomes a portable path, is never read, never entered, never sent.
            // '\' is a folder separator and ':' a drive or file-stream mark on Windows, so the name would place as another
            // file there; "." and ".." would climb out of the folder.
            guard PortablePath.validSegment(name) else { unportable += 1; cannotTravel += 1; continue }
            switch walk(local + "/" + name, inherited: holdsKeys, explicit: false, above: here) {
            case .folder: folders.append(name)
            case .found(let location): files.append(location)
            case .excluded: left += 1
            case .nothing: break
            case .doubt: sure = false
            }
          }
          if sure { ports.folders?.learn(local, holdsKeys: holdsKeys, folders: folders, found: files, excluded: left, unportable: cannotTravel) }
          return .folder
        case .file:
          if let location = classified(path, lowered: lowered, keyFolder: keyFolder) ?? (explicit ? Location(file: path) : nil) {
            found[path] = location
            if location.format == .ssh { configurationQueue.append(location) }
            return .found(location)
          }
          return .nothing
        case .symbolicLink:
          if explicit || classified(path, lowered: lowered, keyFolder: keyFolder) != nil {
            waiting.append(Waiting(file: path, reason: .unsafePath))
            return .doubt
          }
          return .nothing
        case .missing:
          if explicit { waiting.append(Waiting(file: path, reason: .unreadable)) }
          return .doubt
        case .other: return .nothing
        }
      } catch {
        if let path = try? ports.paths.export(local) { waiting.append(Waiting(file: path, reason: .unreadable)) }
        else { waiting.append(Waiting(file: home.identity, reason: .unsafePath)) }
        return .doubt
      }
    }
    walk(home.localPath, inherited: false, explicit: false)
    for reference in references { walk(reference, inherited: false, explicit: true) }
    var scanned: Set<PortablePath> = []
    while let configuration = configurationQueue.popLast() {
      guard scanned.insert(configuration.file).inserted else { continue }
      do {
        let local = try ports.paths.project(configuration.file)
        let bytes = try ports.configuration(local)
        guard let text = String(data: bytes, encoding: .utf8) else {
          if ports.passesOverOddLines { continue }
          throw Failure.invalidRecord
        }
        for line in text.components(separatedBy: .newlines) {
          let known = waiting.count
          do {
          let words = try BackendArrivalSSH.words(line)
          guard let directive = words.first?.lowercased(), ["identityfile", "include"].contains(directive) else { continue }
          for value in words.dropFirst() where value.lowercased() != "none" {
            if directive == "identityfile", !value.hasPrefix("/"), !value.hasPrefix("~/") { throw BackendArrivalSSH.Failure.unresolvedPath }
            let path = try BackendArrivalSSH.referencedPath(value, paths: ports.paths,
              relativeTo: try BackendArrivalSSH.includeBase(ports.paths), allowGlobs: directive == "include")
            let matches = try expand(path, ports: ports, unportable: &unportable)
            for match in matches {
              if omit(match) { excluded += 1; continue }
              let resolved = try ports.paths.project(match)
              walk(resolved, inherited: false, explicit: true)
              if directive == "include", found[match] != nil {
                let included = Location(file: match, category: .sshHost, format: .ssh)
                found[match] = included; configurationQueue.append(included)
              }
            }
          }
          } catch { guard ports.passesOverOddLines else { throw error } }
          // What only this line named and could not be reached holds nothing back.
          if ports.passesOverOddLines, waiting.count > known { waiting.removeSubrange(known...) }
        }
      } catch { waiting.append(Waiting(file: configuration.file, reason: .unresolvedReference)) }
    }
    return Discovery(locations: found.values.sorted { $0.file.template < $1.file.template }, waiting: waiting, excluded: excluded,
      unportable: unportable)
  }

  /// `unportable`: counts the names a glob matched that cannot travel; they are left out, as in the walk.
  private static func expand(_ path: PortablePath, ports: DiscoveryPorts, unportable: inout Int) throws -> [PortablePath] {
    var paths = [try PortablePath(anchor: path.anchor, projectId: path.projectId, rootId: path.rootId)]
    for segment in path.segments {
      var next: [PortablePath] = []
      for parent in paths {
        let names = try (segment.contains(where: { "*?[".contains($0) }) ? ports.children(ports.paths.project(parent)) : [segment])
        for name in names where fnmatch(segment, name, FNM_PERIOD) == 0 {
          guard PortablePath.validSegment(name) else { unportable += 1; continue }
          let candidate = try PortablePath(anchor: path.anchor, projectId: path.projectId, rootId: path.rootId, segments: parent.segments + [name])
          if excludedAuthentication(candidate) || ports.excluded(candidate) { continue }
          next.append(candidate)
        }
      }
      paths = next
    }
    return paths
  }

  public struct Sealed: Codable, Equatable, Sendable {
    public let reference: String
    public let rawBytes: Int64
    public let rawSha256: String
    public init(reference: String, rawBytes: Int64, rawSha256: String) {
      self.reference = reference; self.rawBytes = rawBytes; self.rawSha256 = rawSha256
    }
  }
  public struct Identity: Codable, Equatable, Sendable {
    public let recordId: String
    public let versionId: String
    public let parents: [String]
    public let originDeviceId: String
    public let modifiedAt: Int64
    public init(recordId: String, versionId: String, parents: [String], originDeviceId: String, modifiedAt: Int64) {
      self.recordId = recordId; self.versionId = versionId; self.parents = parents
      self.originDeviceId = originDeviceId; self.modifiedAt = modifiedAt
    }
  }
  public struct Record: Codable, Equatable, Sendable {
    public let identity: Identity
    public let location: Location
    public let sealed: Sealed
    public let permissions: UInt16
    public let keyEpoch: Int
    /// Inside the sealed keys index. Only declared path leaves are portable; the original file
    /// remains in sealed for raw equivalence and inert conflict/version recovery.
    public let ssh: BackendArrivalSSH.Configuration?
    public var storageClass: CloudStorageClass { .secrets }
    public var secretRefs: [String] { [sealed.reference] }
    public init(identity: Identity, location: Location, sealed: Sealed, keyEpoch: Int,
      ssh: BackendArrivalSSH.Configuration? = nil) {
      self.identity = identity; self.location = location; self.sealed = sealed
      self.permissions = 0o600; self.keyEpoch = keyEpoch
      self.ssh = ssh
    }
    public func validate() throws {
      try location.file.validate()
      guard !identity.recordId.isEmpty, !identity.versionId.isEmpty, !identity.originDeviceId.isEmpty,
        identity.modifiedAt >= 0, !sealed.reference.isEmpty, sealed.rawBytes >= 0,
        sealed.rawSha256.count == 64, sealed.rawSha256.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
        permissions == 0o600, keyEpoch > 0, !excludedAuthentication(location.file),
        (location.format == .ssh) == (ssh != nil) else { throw Failure.invalidRecord }
    }
    /// CONTRACT §3's payload shape. L2g supplies common Entry fields/slices from the same sealed
    /// backing object; no absolute source path or plaintext key enters an ordinary catalog.
    public func payload() throws -> CloudValue {
      try validate()
      var fields: [NativeRPCValue.Field] = [
        .init("category", .string(location.category.rawValue)),
        .init("file", try NativeRPCValue.parseJSON(CloudWire.canonical(location.file))),
        .init("format", .string(location.format.rawValue)),
        .init("permissions", .number(Double(permissions))),
        .init("secretRefs", .array(secretRefs.map { .string($0) }))
      ]
      if let ssh { fields.append(.init("logicalValue", try NativeRPCValue.parseJSON(CloudWire.canonical(ssh)))) }
      return CloudValue(.object(fields))
    }
  }
  public struct Snapshot: Sendable {
    public let records: [Record]
    public let waiting: [Waiting]
    public let complete: Bool
  }
  public struct CapturePorts: Sendable {
    public let disposition: @Sendable (PortablePath) async throws -> Admission
    /// Hash/stream/seal through the existing secrets root. Recheck file facts while reading. For
    /// managed keychains use their logical owner, never copy a live keychain database.
    public let seal: @Sendable (Location) async throws -> Sealed
    /// Account-bound durable identity/version owner; identical imported bytes reuse their version.
    public let identity: @Sendable (Location, Sealed) async throws -> Identity
    public let ssh: @Sendable (Location) async throws -> SSHValue
    public init(disposition: @escaping @Sendable (PortablePath) async throws -> Admission,
      seal: @escaping @Sendable (Location) async throws -> Sealed,
      identity: @escaping @Sendable (Location, Sealed) async throws -> Identity,
      ssh: @escaping @Sendable (Location) async throws -> SSHValue = { _ in throw Failure.invalidRecord }) {
      self.disposition = disposition; self.seal = seal; self.identity = identity
      self.ssh = ssh
    }
  }
  public struct SSHValue: Sendable {
    public let configuration: BackendArrivalSSH.Configuration
    public let rawSha256: String
    public init(configuration: BackendArrivalSSH.Configuration, rawSha256: String) {
      self.configuration = configuration; self.rawSha256 = rawSha256
    }
  }

  /// Union with the last published set: absence or a failed read never creates delete authority.
  public static func capture(_ discovery: Discovery, known: [Record], keyEpoch: Int,
    ports: CapturePorts) async -> Snapshot {
    var records: [PortablePath: Record] = [:], waiting = discovery.waiting
    for record in known {
      if records[record.location.file] != nil {
        waiting.append(Waiting(file: record.location.file, reason: .verificationFailed))
      } else { records[record.location.file] = record }
    }
    let locations = Dictionary(discovery.locations.map { ($0.file, $0) }, uniquingKeysWith: { first, _ in first })
    for path in Set(records.keys).union(locations.keys).sorted(by: { $0.template < $1.template }) {
      do {
        if excludedAuthentication(path) { records.removeValue(forKey: path); continue }
        switch try await ports.disposition(path) {
        // Cloud-only/Bin admission withholds local bytes. A known live catalog entry is preserved
        // until the existing owner supplies its explicit scoped removal, never by this scan.
        case .withheld: continue
        case .keepPublished: continue
        case .active: break
        }
        guard let location = locations[path] else { continue }
        let sealed = try await ports.seal(location)
        var configuration: BackendArrivalSSH.Configuration?
        if location.format == .ssh {
          let value = try await ports.ssh(location)
          guard value.rawSha256 == sealed.rawSha256 else { throw Failure.changed }
          configuration = value.configuration
        }
        let record = Record(identity: try await ports.identity(location, sealed), location: location,
          sealed: sealed, keyEpoch: keyEpoch, ssh: configuration)
        try record.validate(); records[path] = record
      } catch CloudFailure.secretsLocked { waiting.append(Waiting(file: path, reason: .locked))
      } catch { waiting.append(Waiting(file: path, reason: .sealFailed)) }
    }
    return Snapshot(records: records.values.sorted { $0.identity.recordId < $1.identity.recordId }, waiting: waiting,
      complete: discovery.complete && waiting.isEmpty)
  }

  public enum Outcome: String, Sendable { case applied, alreadyPresent, keptVersion, suppressed, waiting }
  public struct Placement: Sendable {
    public let recordId: String
    public let outcome: Outcome
    public let reason: Reason?
  }
  public struct PlacePorts: Sendable {
    public let paths: BackendArrivalPaths
    public let disposition: @Sendable (Record) async throws -> LocalState
    /// Must durably retain the authenticated version in the existing encrypted keeper BEFORE
    /// placement, including conflicts and failed writes. It must not add an AI Bin interface.
    public let retain: @Sendable (Record) async throws -> Void
    /// Whole operation runs under the existing kind's writer lease, including disposition recheck,
    /// no-clobber file placement or logical SSH merge, and read-back verification. A successful
    /// keep-both outcome verifies the retained incoming version, not just a different local file.
    public let commit: @Sendable (Record, String) async throws -> Outcome
    public init(paths: BackendArrivalPaths, disposition: @escaping @Sendable (Record) async throws -> LocalState,
      retain: @escaping @Sendable (Record) async throws -> Void,
      commit: @escaping @Sendable (Record, String) async throws -> Outcome) {
      self.paths = paths; self.disposition = disposition; self.retain = retain; self.commit = commit
    }
  }

  public static func place(_ records: [Record], ports: PlacePorts) async -> [Placement] {
    var results: [Placement] = []
    for record in records {
      do {
        try record.validate()
        // No bytes are opened, retained or placed for an excluded local disposition.
        switch try await ports.disposition(record) {
        case .notOnThisDevice, .onlyOnThisDevice, .syncOff:
          results.append(Placement(recordId: record.identity.recordId, outcome: .suppressed, reason: nil)); continue
        case .required: break
        }
        try await ports.retain(record)
        let destination = try ports.paths.project(record.location.file)
        let outcome = try await ports.commit(record, destination)
        results.append(Placement(recordId: record.identity.recordId, outcome: outcome, reason: outcome == .waiting ? .verificationFailed : nil))
      } catch CloudFailure.secretsLocked {
        results.append(Placement(recordId: record.identity.recordId, outcome: .waiting, reason: .locked))
      } catch {
        results.append(Placement(recordId: record.identity.recordId, outcome: .waiting, reason: .verificationFailed))
      }
    }
    return results
  }

  /// Use these existing owners for app/API/MCP/server/project secrets, including their current
  /// identities, version keeper, Cloud/Everywhere attribution and manual grouped Bin. L4c adds no
  /// competing secret database or Bin tooling. L2g passes the account's already-admitted stores.
  public struct LogicalOwner: Sendable {
    public let store: any CloudSecretsDeletingStore & CloudDeleteOwning
    public init(projectSecrets: BackendProjectSecretFilesStore) { self.store = projectSecrets }
    public init(saved: BackendProjectSecretFilesSavedDeleteOwner) { self.store = saved }
    public func capture() async throws -> [CloudSecretRecord] { try await store.capture() }
    public func place(_ record: CloudSecretRecord, version: String? = nil, removalGroup: String? = nil) async throws -> CloudApplyStatus {
      try await store.validate(record)
      let outcome: CloudApplyStatus
      if let version { outcome = try await store.mergeVersioned(record, version: version, removalGroup: removalGroup) }
      else if let removalGroup { outcome = try await store.mergeReintroduced(record, removalGroup: removalGroup) }
      else { outcome = try await store.merge(record) }
      guard try await store.verify(record, outcome: outcome) else { throw Failure.changed }
      return outcome
    }
    /// Pending explicit owner actions only, never Bin enumeration. Attribution/scope/group stays
    /// sealed and reuses the joined wire conversions; no short scan becomes removal authority.
    public func removals() async throws -> [(CloudSecretRemoval, ArrivalRemoval)] {
      try await store.captureRemovals().map { removal in
        guard case .intent(let intent) = try CloudDeleteTravel.read(removal.fields,
          place: removal.recordId, mac: removal.mac, at: removal.at) else { throw CloudDeleteRuleError.invalidTravelFields }
        return (removal, try BackendArrivalRecords.sealedRemoval(intent, kind: "keys"))
      }
    }
    public func placeRemoval(_ removal: CloudSecretRemoval) async throws -> CloudApplyStatus {
      try await store.validateRemoval(removal)
      let outcome = try await store.mergeRemoval(removal)
      guard try await store.verifyRemoval(removal, outcome: outcome) else { throw Failure.changed }
      return outcome
    }
  }

  /// Descriptor-relative filesystem helpers. The caller holds its existing writer lease. No
  /// rename ever overwrites a different key; those bytes remain in the encrypted version keeper.
  public enum Disk {
    /// 31 Dec: a backup program (Google Drive's) keeps a second name on his files while it saves them, and such a key file
    /// was not read, so it was missing in the Cloud. `manyNames`: a file of this very user may have more names. Where the
    /// app writes, it writes a new file under the one name and the other name keeps the old bytes.
    static func readable(_ info: stat, manyNames: Bool) -> Bool { info.st_nlink == 1 || (manyNames && info.st_uid == geteuid()) }
    /// Not written while it was read. A second name that came or went moves only the change time.
    static func unmoved(_ before: stat, _ after: stat, manyNames: Bool) -> Bool {
      (before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec)
        || (manyNames && before.st_nlink != after.st_nlink)
    }
    /// Released sync splits key files into ordinary protected records. Descriptor-relative IO
    /// keeps links out; the range size is a wire boundary, not a total file-size limit.
    public static func chunks(_ path: String, size: Int = 16 * 1024) throws -> [Data] {
      guard size > 0, size <= 16 * 1024 else { throw Failure.invalidRecord }
      let (parent, name) = try Self.parent(path); defer { close(parent) }
      let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard fd >= 0 else { throw Failure.io }; defer { close(fd) }
      var before = stat()
      guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
        readable(before, manyNames: true), before.st_size >= 0 else { throw Failure.unsafePath }
      var result: [Data] = [], remaining = before.st_size
      repeat {
        var data = Data(count: min(size, Int(remaining))), offset = 0
        while offset < data.count {
          let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress?.advanced(by: offset), $0.count - offset) }
          if count < 0, errno == EINTR { continue }
          guard count > 0 else { throw Failure.io }; offset += count
        }
        result.append(data); remaining -= Int64(data.count)
      } while remaining > 0
      var after = stat()
      guard fstat(fd, &after) == 0, before.st_ino == after.st_ino, before.st_size == after.st_size,
        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
        unmoved(before, after, manyNames: true)
      else { throw Failure.changed }
      return result
    }
    public static func chunksHash(_ chunks: [Data]) -> String {
      var hash = SHA256()
      for chunk in chunks { hash.update(data: chunk) }
      return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public static func addChunks(_ chunks: [Data], to path: String, sha256: String, mode: UInt16, replacing expected: String? = nil) throws -> Outcome {
      guard chunksHash(chunks) == sha256 else { throw Failure.changed }
      let (parent, name) = try Self.parent(path, create: true); defer { close(parent) }
      var info = stat(), replacing = false
      if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
        let current = try chunksHash(Self.chunks(path))
        if current == sha256 { return .alreadyPresent }
        guard expected == current else { return .keptVersion }
        replacing = true
      } else { guard errno == ENOENT else { throw Failure.io } }
      let temporary = ".td-key-" + UUID().uuidString.lowercased()
      let fd = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(mode & 0o700))
      guard fd >= 0 else { throw Failure.io }; defer { close(fd); unlinkat(parent, temporary, 0) }
      guard fchmod(fd, mode_t(mode & 0o700)) == 0 else { throw Failure.io }
      for chunk in chunks {
        var offset = 0
        while offset < chunk.count {
          let count = chunk.withUnsafeBytes { Darwin.write(fd, $0.baseAddress?.advanced(by: offset), $0.count - offset) }
          if count < 0, errno == EINTR { continue }
          guard count > 0 else { throw Failure.io }; offset += count
        }
      }
      guard fsync(fd) == 0 else { throw Failure.io }
      if replacing {
        guard try chunksHash(Self.chunks(path)) == expected else { return .keptVersion }
        guard renameat(parent, temporary, parent, name) == 0, fsync(parent) == 0,
          try chunksHash(Self.chunks(path)) == sha256 else { throw Failure.io }
        return .applied
      }
      if linkat(parent, temporary, parent, name, 0) != 0 {
        guard errno == EEXIST else { throw Failure.io }
        return try chunksHash(Self.chunks(path)) == sha256 ? .alreadyPresent : .keptVersion
      }
      guard unlinkat(parent, temporary, 0) == 0, fsync(parent) == 0,
        try chunksHash(Self.chunks(path)) == sha256 else { throw Failure.io }
      return .applied
    }
    private static let smallFileBytes = 8 * 1024 * 1024
    private static func directory(_ path: String, create: Bool = false) throws -> Int32 {
      guard path.hasPrefix("/"), !path.contains("\0") else { throw Failure.unsafePath }
      var fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
      guard fd >= 0 else { throw Failure.io }
      do {
        for part in ArrivalNativeSystemPath.path(path).split(separator: "/").map(String.init) {
          guard PortablePath.validSegment(part) else { throw Failure.unsafePath }
          if create, mkdirat(fd, part, 0o700) != 0, errno != EEXIST { throw Failure.io }
          let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard next >= 0 else { if errno == ENOENT { throw Failure.missing }; throw Failure.unsafePath }
          close(fd); fd = next
        }
        return fd
      } catch { close(fd); throw error }
    }
    private static func parent(_ path: String, create: Bool = false) throws -> (Int32, String) {
      let url = URL(fileURLWithPath: path)
      let name = url.lastPathComponent
      guard path.hasPrefix("/"), !path.contains("\0"),
        path.split(separator: "/").allSatisfy({ PortablePath.validSegment(String($0)) }), PortablePath.validSegment(name) else { throw Failure.unsafePath }
      return (try directory(url.deletingLastPathComponent().path, create: create), name)
    }
    public static func node(_ path: String) throws -> Node {
      if path == "/" { return .directory }
      let fd: Int32, name: String
      do { (fd, name) = try parent(path) }
      catch Failure.missing { return .missing }
      defer { close(fd) }
      var info = stat()
      guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
        if errno == ENOENT { return .missing }; throw Failure.io
      }
      switch info.st_mode & S_IFMT {
      case S_IFDIR: return .directory
      case S_IFREG: return .file
      case S_IFLNK: return .symbolicLink
      default: return .other
      }
    }
    public static func children(_ path: String) throws -> [String] {
      let fd = try directory(path)
      guard let stream = fdopendir(fd) else { close(fd); throw Failure.io }
      defer { closedir(stream) }
      var names: [String] = []
      errno = 0
      while let entry = readdir(stream) {
        let name = withUnsafePointer(to: &entry.pointee.d_name) {
          $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
        }
        if name != ".", name != ".." { names.append(name) }
        errno = 0
      }
      guard errno == 0 else { throw Failure.io }
      return names
    }
    /// 15 Dec 2026 (CPU-SAMPLE-0.23.6.15): `node` and `children` for ONE walk, with the same answers and refusals. The
    /// plain helpers opened every folder from `/` again for every name (a fifth of the key-file walk); here each folder
    /// is opened once, from the folder above it, with the same descriptor-relative no-link rules, and only the folders on
    /// the current path stay open. It also notes each listed folder as it was just before it was listed (`Stamp`) and
    /// each name it was asked about outside those folders, so a later look can tell whether anything can have changed.
    public final class Walk: @unchecked Sendable {
      public struct Stamp: Equatable, Sendable {
        let device: Int64, inode: UInt64, modified: Int, modifiedNanos: Int, changed: Int, changedNanos: Int
        init(_ info: stat) {
          device = Int64(info.st_dev); inode = UInt64(info.st_ino)
          modified = Int(info.st_mtimespec.tv_sec); modifiedNanos = Int(info.st_mtimespec.tv_nsec)
          changed = Int(info.st_ctimespec.tv_sec); changedNanos = Int(info.st_ctimespec.tv_nsec)
        }
        /// The folder as it is now (nil when it cannot be read).
        public static func now(_ path: String) -> Stamp? {
          var info = stat()
          return lstat(ArrivalNativeSystemPath.path(path), &info) == 0 ? Stamp(info) : nil
        }
        /// Changed at or after `seconds` (since 1970).
        func since(_ seconds: Double) -> Bool {
          Double(modified) + Double(modifiedNanos) / 1e9 >= seconds || Double(changed) + Double(changedNanos) / 1e9 >= seconds
        }
      }
      private let lock = NSLock()
      private var root: Int32 = -1
      private var held: [(name: String, fd: Int32)] = []
      private var listed: [String: Stamp] = [:]
      private var asked: [String: Node] = [:]
      private var whole = true
      public init() {}
      deinit {
        for entry in held { close(entry.fd) }
        if root >= 0 { close(root) }
      }
      /// What this walk listed (each folder as it was just before), the names it was asked about outside those folders,
      /// and whether every listing and look went this way without a failure.
      public var record: (listed: [String: Stamp], asked: [String: Node], whole: Bool) { lock.withLock { (listed, asked, whole) } }
      /// The folder's stamp as it was just before this walk listed it.
      func stamp(_ folder: String) -> Stamp? { lock.withLock { listed[folder] } }
      /// Whether the folder still is what `stamp` says; then it counts as listed by this walk too.
      func unchanged(_ folder: String, since stamp: Stamp) -> Bool {
        guard Self.plain(folder), Stamp.now(folder) == stamp else { return false }
        lock.withLock { listed[folder] = stamp }
        return true
      }
      public func node(_ path: String) throws -> Node {
        guard Self.plain(path) else { lock.withLock { whole = false }; return try Disk.node(path) }
        do {
          let parts = path.split(separator: "/").map(String.init)
          guard parts.allSatisfy(PortablePath.validSegment), let name = parts.last else { throw Failure.unsafePath }
          let folder = "/" + parts.dropLast().joined(separator: "/")
          return try lock.withLock {
            var result = Node.missing
            do {
              let fd = try open(folder)
              var info = stat()
              if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                switch info.st_mode & S_IFMT {
                case S_IFDIR: result = .directory
                case S_IFREG: result = .file
                case S_IFLNK: result = .symbolicLink
                default: result = .other
                }
              } else if errno != ENOENT { throw Failure.io }
            } catch Failure.missing {}
            if listed[folder] == nil { asked[path] = result }
            return result
          }
        } catch { lock.withLock { whole = false }; throw error }
      }
      public func children(_ path: String) throws -> [String] {
        guard Self.plain(path) || path == "/" else { lock.withLock { whole = false }; return try Disk.children(path) }
        do {
          return try lock.withLock {
            let folder = try open(path)
            let fd = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.io }
            var info = stat()
            let stamp = fstat(fd, &info) == 0 ? Stamp(info) : nil
            guard let stream = fdopendir(fd) else { close(fd); throw Failure.io }
            defer { closedir(stream) }
            var names: [String] = []
            errno = 0
            while let entry = readdir(stream) {
              let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
              }
              if name != ".", name != ".." { names.append(name) }
              errno = 0
            }
            guard errno == 0 else { throw Failure.io }
            if let stamp { listed[path] = stamp } else { whole = false }
            return names
          }
        } catch { lock.withLock { whole = false }; throw error }
      }
      /// An absolute path with no empty part, no trailing slash and no NUL: the only kind this walker takes itself.
      private static func plain(_ path: String) -> Bool {
        path.hasPrefix("/") && path != "/" && !path.hasSuffix("/") && !path.contains("//") && !path.contains("\0")
      }
      /// The folder's descriptor, opened part by part as `directory` opens it from `/`, reusing the open folders it shares
      /// with the last one. Under `lock`; the caller never closes it.
      private func open(_ folder: String) throws -> Int32 {
        if root < 0 {
          root = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
          guard root >= 0 else { throw Failure.io }
        }
        let parts = ArrivalNativeSystemPath.path(folder).split(separator: "/").map(String.init)
        var keep = 0
        while keep < min(parts.count, held.count), held[keep].name.utf8.elementsEqual(parts[keep].utf8) { keep += 1 }
        while held.count > keep { close(held.removeLast().fd) }
        var fd = held.last?.fd ?? root
        for part in parts[keep...] {
          guard PortablePath.validSegment(part) else { throw Failure.unsafePath }
          let next = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard next >= 0 else { if errno == ENOENT { throw Failure.missing }; throw Failure.unsafePath }
          held.append((part, next)); fd = next
        }
        return fd
      }
    }
    /// Only small classified configuration reads use this helper. Large assets use the bulk
    /// seal/placement ports; a large config is Waiting rather than silently truncated.
    public static func read(_ path: String) throws -> Data {
      let (parent, name) = try Self.parent(path); defer { close(parent) }
      return try readAt(parent, name)
    }
    /// The same for a file that is only read, never the place of an arriving one (`readable`).
    static func readShared(_ path: String) throws -> Data {
      let (parent, name) = try Self.parent(path); defer { close(parent) }
      return try readAt(parent, name, manyNames: true)
    }
    private static func readAt(_ parent: Int32, _ name: String, secureMode: Bool = false, manyNames: Bool = false) throws -> Data {
      let fd = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw Failure.io }; defer { close(fd) }
      var before = stat()
      guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
        readable(before, manyNames: manyNames), before.st_size >= 0, before.st_size <= smallFileBytes else { throw Failure.unsafePath }
      var bytes = Data(count: Int(before.st_size)), offset = 0
      while offset < bytes.count {
        let count = bytes.withUnsafeMutableBytes { buffer in
          Darwin.read(fd, buffer.baseAddress?.advanced(by: offset), buffer.count - offset)
        }
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw Failure.io }; offset += count
      }
      var after = stat()
      guard fstat(fd, &after) == 0, before.st_size == after.st_size,
        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
        unmoved(before, after, manyNames: manyNames) else { throw Failure.changed }
      if secureMode { guard fchmod(fd, 0o600) == 0, fsync(fd) == 0 else { throw Failure.io } }
      return bytes
    }
    public static func hash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }

    /// The SSH owner calls this only for a successful safe logical merge, under its writer lease.
    /// Originals/conflicts have already been retained sealed. Expected bytes prevent a stale read
    /// from replacing an edit; ordinary key files always use additive add instead.
    public static func replaceConfiguration(_ bytes: Data, at path: String, expecting: Data) throws {
      guard bytes.count <= smallFileBytes else { throw Failure.invalidRecord }
      let (parent, name) = try Self.parent(path); defer { close(parent) }
      guard try readAt(parent, name) == expecting else { throw Failure.conflict }
      let temporary = ".td-key-" + UUID().uuidString.lowercased()
      let fd = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw Failure.io }
      defer { close(fd); unlinkat(parent, temporary, 0) }
      guard fchmod(fd, 0o600) == 0 else { throw Failure.io }
      var offset = 0
      while offset < bytes.count {
        let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress?.advanced(by: offset), $0.count - offset) }
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw Failure.io }; offset += count
      }
      guard fsync(fd) == 0 else { throw Failure.io }
      guard try readAt(parent, name) == expecting else { throw Failure.conflict }
      guard renameat(parent, temporary, parent, name) == 0, fsync(parent) == 0,
        try readAt(parent, name) == bytes else { throw Failure.io }
    }

    /// Atomic additive restore; expected hashes bind the opened secret to its sealed metadata.
    /// Existing different bytes are never removed. Retain them through PlacePorts.retain first.
    /// This small-file helper is not the bulk writer: larger assets use CloudArrivalPlacement.
    public static func add(_ bytes: Data, to path: String, expected: Sealed) throws -> Outcome {
      guard bytes.count <= smallFileBytes else { throw Failure.invalidRecord }
      guard Int64(bytes.count) == expected.rawBytes, hash(bytes) == expected.rawSha256 else { throw Failure.changed }
      let (parent, name) = try Self.parent(path, create: true); defer { close(parent) }
      var info = stat()
      if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
        let current = try readAt(parent, name)
        if current == bytes {
          guard try readAt(parent, name, secureMode: true) == bytes else { throw Failure.changed }
        }
        return current == bytes ? .alreadyPresent : .keptVersion
      }
      guard errno == ENOENT else { throw Failure.io }
      let temporary = ".td-key-" + UUID().uuidString.lowercased()
      let fd = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard fd >= 0 else { throw Failure.io }
      defer { close(fd); unlinkat(parent, temporary, 0) }
      guard fchmod(fd, 0o600) == 0 else { throw Failure.io }
      var offset = 0
      while offset < bytes.count {
        let count = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress?.advanced(by: offset), $0.count - offset) }
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { throw Failure.io }; offset += count
      }
      guard fsync(fd) == 0 else { throw Failure.io }
      if linkat(parent, temporary, parent, name, 0) != 0 {
        guard errno == EEXIST else { throw Failure.io }
        return try readAt(parent, name) == bytes ? .alreadyPresent : .keptVersion
      }
      // Drop the staging link before readAt's single-link invariant is checked.
      guard unlinkat(parent, temporary, 0) == 0, fsync(parent) == 0, try readAt(parent, name) == bytes else { throw Failure.io }
      return .applied
    }
  }
}
