import Darwin
import Foundation
import TerminalDeckNativeCore

/// The released chat owner supplies these relationships, before capture policy filters.
/// This is ordinary owner metadata carried by I20's existing file adapter, not an Arrival catalogue.
public struct BackendCloudReleasedChatCut: Sendable {
  public struct Relationship: Sendable {
    public let path: URL
    public let recursive: Bool
    public let session: String
    public let ref: String?
    public let binned: Bool
    public init(path: URL, recursive: Bool, session: String, ref: String?, binned: Bool) {
      self.path = path; self.recursive = recursive; self.session = session; self.ref = ref; self.binned = binned
    }
  }
  public let relationships: [Relationship]
  public init(relationships: [Relationship]) { self.relationships = relationships }

  /// 26 Dec: every file was compared with every relationship (480 files x 4,400), and each comparison normalised the
  /// path again. A cut is laid out once by path, so a file costs its own depth: one look for itself and one per parent.
  struct Index: Sendable {
    /// Everything said about one path, together (`binned`: every one of them is in the Bin).
    struct Owners: Sendable, Equatable {
      var sessions: Set<String> = []
      var refs: Set<String> = []
      var binned = true
      mutating func add(_ other: Owners) {
        sessions.formUnion(other.sessions); refs.formUnion(other.refs); binned = binned && other.binned
      }
    }
    private var at: [String: Owners] = [:]
    private var below: [String: Owners] = [:]
    init(_ relationships: [Relationship] = []) {
      for relation in relationships {
        let path = relation.path.standardizedFileURL.path
        let owner = Owners(sessions: [relation.session], refs: relation.ref.map { [$0] } ?? [], binned: relation.binned)
        at[path, default: .init()].add(owner)
        if relation.recursive { below[path, default: .init()].add(owner) }
      }
    }
    /// The relationships of this very path, and the recursive ones of every folder above it. nil: none.
    func owners(of path: String) -> Owners? {
      var found = at[path]
      guard !below.isEmpty else { return found }
      var index = path.startIndex
      while let slash = path[index...].firstIndex(of: "/") {
        if let above = below[String(path[..<slash])] { if found == nil { found = above } else { found?.add(above) } }
        index = path.index(after: slash)
      }
      return found
    }
  }
}

final class BackendCloudReleasedChatLinks: @unchecked Sendable {
  struct Link: Codable, Sendable, Equatable {
    var sessions: Set<String> = []
    var refs: Set<String> = []
    var binned = false
    private enum CodingKeys: String, CodingKey { case sessions, refs, binned }
    func encode(to encoder: any Encoder) throws {
      var box = encoder.container(keyedBy: CodingKeys.self)
      try box.encode(sessions.sorted(), forKey: .sessions)
      try box.encode(refs.sorted(), forKey: .refs)
      try box.encode(binned, forKey: .binned)
    }
  }
  struct Saved: Codable {
    let device: String
    let links: [String: Link]
    var roots: [String: [String]]? = nil
  }
  private let lock = NSLock()
  private var local: [String: Link] = [:]
  private var localLoaded = false
  private var relationships = BackendCloudReleasedChatCut.Index()
  /// The saved file as it was last written or read back whole: these roots, and the file's own identity, size and time.
  private var saved: (roots: [String: [String]], stamp: String)?
  private var sourceRoots: [String: URL] = [:]
  private var imported: [String: (String, Saved)] = [:]
  private var declarations: [String: BackendCloudBrainFilesSource] = [:]
  let directory: URL
  let device: String
  let gate: BackendReleasedChatGate
  let isListed: @Sendable (Set<String>, Set<String>) async -> Bool?
  init(directory: URL, device: String, gate: BackendReleasedChatGate,
    isListed: @escaping @Sendable (Set<String>, Set<String>) async -> Bool?) {
    self.directory = directory; self.device = device; self.gate = gate; self.isListed = isListed
  }
  func declareSources(_ sources: [BackendCloudBrainFilesSource]) {
    lock.withLock {
      declarations = Dictionary(sources.map { ($0.sourceId, $0) }, uniquingKeysWith: { a, _ in a })
      sourceRoots = declarations.mapValues(\.root)
    }
  }
  private var exportRoot: URL { directory.appendingPathComponent("links-out") }
  private var importRoot: URL { directory.appendingPathComponent("links-in") }
  func source(_ id: String? = nil) -> BackendCloudBrainFilesSource? {
    let source = id ?? "chat-links-" + device
    guard source.hasPrefix("chat-links-"), let uuid = UUID(uuidString: String(source.dropFirst(11))) else { return nil }
    let owner = uuid.uuidString.lowercased()
    return .init(sourceId: source, root: owner == device ? exportRoot : importRoot,
      include: [owner + ".json"], projection: .createOnly(transform: { _, bytes in
        let saved = try JSONDecoder().decode(Saved.self, from: bytes)
        guard saved.device == owner else { throw CloudFailure.invalidRequest }
        return bytes
      }))
  }
  private func key(_ source: String, _ relative: String) -> String { source + "\n" + relative }
  func captureAllowed(source: String, relative: String) -> Bool {
    if source.hasPrefix("chat-links-") { return true }
    return lock.withLock {
      guard let root = sourceRoots[source] else { return local[key(source, relative)]?.binned != true }
      return captureAllowedLocked(key: key(source, relative), path: root.appendingPathComponent(relative).standardizedFileURL.path)
    }
  }
  func providerCaptureAllowed(_ file: CloudConversationFile) -> Bool {
    guard let key = try? CloudConversationIdentity.file(provider: file.root.provider, deviceID: device,
      sourceID: file.root.sourceID, relativePath: file.relativePath) else { return false }
    return lock.withLock { captureAllowedLocked(key: key, path: file.root.directory.appendingPathComponent(file.relativePath).standardizedFileURL.path) }
  }
  /// All positive associations come from the retained uploader's actual source paths and session IDs.
  /// A missing list/file never authors a delete. The only withholding bit is its existing binned mark.
  private func captureAllowedLocked(key: String, path: String) -> Bool {
    if let related = relationships.owners(of: path) {
      guard let known = local[key], !related.binned else { return false }
      return related.sessions.isSubset(of: known.sessions)
    }
    return local[key]?.binned != true
  }
  func update(cut: BackendCloudReleasedChatCut, roots: [CloudConversationRoot], sources: [BackendCloudBrainFilesSource]) async throws {
    _ = try gate.current()
    if !lock.withLock({ localLoaded }) {
      let store = try BackendTaskPersistence(directory: exportRoot)
      if let bytes = try store.readOwnedBytes(device + ".json", maximumBytes: 64 * 1024 * 1024) {
        let saved = try JSONDecoder().decode(Saved.self, from: bytes)
        guard saved.device == device else { throw CloudFailure.invalidRequest }
        lock.withLock { local = saved.links }
      }
      lock.withLock { localLoaded = true }
    }
    let old = lock.withLock { local }
    let index = BackendCloudReleasedChatCut.Index(cut.relationships)
    var made: [String: Link] = [:]
    func admit(key: String, file: URL) {
      guard let owners = index.owners(of: file.standardizedFileURL.path) else { return }
      var link = old[key] ?? Link()
      link.sessions.formUnion(owners.sessions)
      link.refs.formUnion(owners.refs)
      link.binned = owners.binned
      made[key] = link
    }
    // No roots: the raw archive is off, and only the app's own files are linked.
    var cursor: CloudConversationEnumerator?
    if !roots.isEmpty { cursor = try CloudConversationEnumerator(roots: roots) }
    while let file = try await cursor?.next() {
      try Task.checkCancellation(); _ = try gate.current()
      let key = try CloudConversationIdentity.file(provider: file.root.provider, deviceID: device,
        sourceID: file.root.sourceID, relativePath: file.relativePath)
      admit(key: key, file: file.root.directory.appendingPathComponent(file.relativePath))
    }
    for source in sources {
      let walk = BackendCloudBrainFilesWalk.run(source)
      for relative in walk.files { admit(key: source.sourceId + "\n" + relative, file: source.root.appendingPathComponent(relative)) }
    }
    // A missing file/list is not a deletion and never loses an earlier owner relationship.
    for (key, value) in old where made[key] == nil { made[key] = value }
    let roots = Dictionary(sources.map { source in
      (source.sourceId, Array(Set([source.root.standardizedFileURL.path, source.root.resolvingSymlinksInPath().standardizedFileURL.path])).sorted())
    }, uniquingKeysWith: { a, _ in a })
    let name = device + ".json", file = exportRoot.appendingPathComponent(name).path
    // Nothing in it changed, and the file is the one last written or read back here: not encoded or read again.
    let known = lock.withLock { saved }
    var bytes: Data?
    if known == nil || known?.roots != roots || known?.stamp != Self.stamp(file) || made != old {
      let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
      bytes = try encoder.encode(Saved(device: device, links: made, roots: roots))
    }
    try gate.current().withMutation {
      if let bytes {
        let store = try BackendTaskPersistence(directory: exportRoot, ownership: .exclusive)
        if try store.readOwnedBytes(name, maximumBytes: 64 * 1024 * 1024) != bytes { try store.writeBytes(name, data: bytes) }
      }
      lock.withLock {
        if bytes != nil { saved = Self.stamp(file).map { (roots, $0) } }
        local = made; relationships = index
        sourceRoots = Dictionary(sources.map { ($0.sourceId, $0.root) }, uniquingKeysWith: { a, _ in a })
      }
    }
  }
  private static func stamp(_ path: String) -> String? {
    var info = stat()
    guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
    return [Int64(info.st_ino), Int64(info.st_size), Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)].map(String.init).joined(separator: " ")
  }
  func metadataExists(origin: String) -> Bool {
    FileManager.default.fileExists(atPath: (origin == device ? exportRoot : importRoot).appendingPathComponent(origin + ".json").path)
  }
  func incomingAllowed(key: String, origin: String) async throws -> Bool {
    return try await incoming(key: key, origin: origin)
  }
  func incomingAllowed(source: String, relative: String, origin: String) async throws -> Bool {
    if source.hasPrefix("chat-links-") { return true }
    return try await incoming(key: source + "\n" + relative, origin: origin)
  }
  private func metadata(origin: String) throws -> Saved? {
    let root = origin == device ? exportRoot : importRoot
    let file = root.appendingPathComponent(origin + ".json")
    guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
    let stamp = String(describing: attributes[.systemFileNumber]) + String(describing: attributes[.modificationDate]) + String(describing: attributes[.size])
    if let value = lock.withLock({ imported[origin].flatMap { $0.0 == stamp ? $0.1 : nil } }) { return value }
    guard let bytes = try BackendTaskPersistence(directory: root).readOwnedBytes(origin + ".json", maximumBytes: 64 * 1024 * 1024) else { return nil }
    let saved = try JSONDecoder().decode(Saved.self, from: bytes)
    guard saved.device == origin else { throw CloudFailure.invalidRequest }
    lock.withLock { imported[origin] = (stamp, saved) }
    return saved
  }
  /// Only actual source-owner roots can rebase a known native field. Message text is never searched.
  func ownedPath(_ path: String, origin: String, file: Bool) throws -> URL? {
    guard path.hasPrefix("/"), !path.contains("\0"), let saved = try metadata(origin: origin), let roots = saved.roots else { return nil }
    let local = lock.withLock { declarations }
    let matches = roots.flatMap { id, aliases in aliases.map { (id, $0) } }
      .filter { path == $0.1 || path.hasPrefix($0.1 + "/") }.sorted { $0.1.count > $1.1.count }
    for (id, original) in matches {
      guard let destination = local[id] else { continue }
      let relative = path == original ? "" : String(path.dropFirst(original.count + 1))
      guard relative.isEmpty || BackendCloudBrainFilesSource.safeRelative(relative), !file || destination.included(relative) else { continue }
      return relative.isEmpty ? destination.root : destination.root.appendingPathComponent(relative)
    }
    return nil
  }
  private func incoming(key: String, origin: String) async throws -> Bool {
    guard let saved = try metadata(origin: origin) else { return false }
    guard let link = saved.links[key] else { return true }
    // Put back is judged by today's released listing, even while the original Mac is off.
    return await isListed(link.sessions, link.refs) == true
  }
}
