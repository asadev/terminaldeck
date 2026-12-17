import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// Disjoint inventory of project/rule/Cloud/artifact files. No legacy file pack, cap, watcher, local
/// write or network call lives here. A caller runs scans off the main actor and supplies account-bound
/// version/protection owners; a raw URL is never used as a travelling identity.
public enum BackendArrivalProjects {
  public enum NodeType: String, Codable, Sendable { case file, directory, symlink, socket, other }
  public struct Node: Equatable, Sendable {
    public let type: NodeType
    public let identity: String
    public let bytes: Int64
    public let modifiedAt: Int64
    public let mode: Int
    public init(type: NodeType, identity: String, bytes: Int64, modifiedAt: Int64, mode: Int) {
      self.type = type
      self.identity = identity
      self.bytes = bytes
      self.modifiedAt = modifiedAt
      self.mode = mode
    }
  }

  public struct Disk: Sendable {
    public let node: @Sendable (URL) throws -> Node
    public let children: @Sendable (URL) throws -> [String]
    public let hash: @Sendable (URL) throws -> String
    public let link: @Sendable (URL) throws -> String
    public let verifyRoot: @Sendable (URL) throws -> Void
    public init(node: @escaping @Sendable (URL) throws -> Node,
                children: @escaping @Sendable (URL) throws -> [String],
                hash: @escaping @Sendable (URL) throws -> String,
                link: @escaping @Sendable (URL) throws -> String,
                verifyRoot: @escaping @Sendable (URL) throws -> Void = { _ in }) {
      self.node = node
      self.children = children
      self.hash = hash
      self.link = link
      self.verifyRoot = verifyRoot
    }
    public static let local = Disk(node: { url in
      var attributes = stat()
      guard lstat(url.path, &attributes) == 0 else { throw CloudFailure.unavailable }
      let type: NodeType
      switch attributes.st_mode & S_IFMT {
      case S_IFREG: type = .file
      case S_IFDIR: type = .directory
      case S_IFLNK: type = .symlink
      case S_IFSOCK: type = .socket
      default: type = .other
      }
      return .init(type: type, identity: "\(attributes.st_dev):\(attributes.st_ino)",
        bytes: attributes.st_size,
        modifiedAt: Int64(attributes.st_mtimespec.tv_sec) * 1000 + Int64(attributes.st_mtimespec.tv_nsec) / 1_000_000,
        mode: Int(attributes.st_mode & 0o7777))
    }, children: { try FileManager.default.contentsOfDirectory(atPath: $0.path) }, hash: { url in
      let descriptor = try BackendArrivalProjects.openRegular(url)
      let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
      do {
        var before = stat()
        guard Darwin.fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG else { throw CloudFailure.unavailable }
        var hash = SHA256()
        var count: Int64 = 0
        while let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty {
          count += Int64(bytes.count)
          hash.update(data: bytes)
        }
        var after = stat()
        guard Darwin.fstat(descriptor, &after) == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size, count == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw CloudFailure.versionChanged }
        try handle.close()
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
      } catch {
        // Preserve the read failure even if closing a failed handle also fails.
        try? handle.close()
        throw error
      }
    }, link: { try FileManager.default.destinationOfSymbolicLink(atPath: $0.path) },
      verifyRoot: { try BackendArrivalProjects.verifyDirectory($0) })
  }

  private static func verifyDirectory(_ url: URL) throws {
    var directory = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard directory >= 0 else { throw CloudFailure.unavailable }
    defer { Darwin.close(directory) }
    for part in ArrivalNativeSystemPath.path(url.path).split(separator: "/").map(String.init) {
      guard part != ".", part != "..", !part.contains("\0") else { throw ArrivalPathFailure.unsafeParent }
      let next = Darwin.openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard next >= 0 else { throw ArrivalPathFailure.unsafeParent }
      Darwin.close(directory)
      directory = next
    }
  }


  public struct Root: Sendable {
    public let sourceId: String
    public let local: URL
    public let path: PortablePath
    public let kind: String
    public let provider: String
    public let profileId: String?
    public init(sourceId: String, local: URL, path: PortablePath, kind: String = "project-folders",
                provider: String = "project", profileId: String? = nil) throws {
      try path.validate()
      guard !sourceId.isEmpty, local.isFileURL,
            ["project-folders", "rules", "cloud-folder", "artifacts"].contains(kind) else { throw CloudFailure.invalidRequest }
      self.sourceId = sourceId
      self.local = URL(fileURLWithPath: local.standardizedFileURL.path, isDirectory: true)
      self.path = path
      self.kind = kind
      self.provider = provider
      self.profileId = profileId
    }
  }

  /// The metadata is part of the immutable original, including for zero-byte shapes.
  /// Never infer a missing shape from the file currently occupying its destination.
  public struct OrdinaryShape: Equatable, Sendable {
    public let type: NodeType
    public let mode: UInt16
    public let modifiedAt: Int64
    public let linkTarget: PortablePath?
  }

  public static func ordinaryShape(_ entry: ArrivalEntry) throws -> OrdinaryShape {
    try entry.validate()
    guard BackendArrivalW1Projects.kinds.contains(entry.kind), entry.storageClass == .brain,
      entry.payloadType == "td-arrival-file-1", let path = entry.path, !path.segments.isEmpty,
      entry.projectId == path.projectId, entry.rootId == path.rootId,
      let type = entry.payload.raw["type"].string.flatMap(NodeType.init(rawValue:)),
      [.file, .directory, .symlink].contains(type),
      let mode = UInt16(exactly: entry.payload.raw["mode"].number ?? 384), mode <= 0o7777,
      let modified = Int64(exactly: entry.payload.raw["mtime"].number ?? Double(entry.modifiedAt)) else {
      throw ArrivalReceiveFailure.unsupportedPlacement
    }
    try CloudArrivalWire.integer(modified)
    let declared = try CloudWire.decode(PortablePath.self, from: CloudWire.canonical(CloudValue(entry.payload.raw["file"])))
    guard declared == path else { throw ArrivalReceiveFailure.unsafePath }
    var target: PortablePath?
    if type != .file {
      guard entry.rawBytes.value == 0, entry.rawSha256 == CloudSyncBytes.hash(Data()),
        entry.normalizedSha256 == nil else { throw ArrivalFailure.invalidWire }
    }
    if type == .symlink {
      target = try CloudWire.decode(PortablePath.self, from: CloudWire.canonical(CloudValue(entry.payload.raw["linkTarget"])))
      try target?.validate()
    }
    return .init(type: type, mode: mode & 0o777, modifiedAt: modified, linkTarget: target)
  }

  public enum Ownership: Sendable {
    case content, code, key, delegatedKey, chat, otherRoot, providerAuthentication
    case madeHere(String)
  }
  public struct Candidate: Sendable {
    public let root: Root
    public let path: PortablePath
    public let local: URL
    public let node: Node
    public let kind: String
    public init(root: Root, path: PortablePath, local: URL, node: Node, kind: String) {
      self.root = root; self.path = path; self.local = local; self.node = node; self.kind = kind
    }
    public var recordId: String {
      "file-" + CloudSyncBytes.hash(Data((root.sourceId + "\n" + path.template).utf8))
    }
  }
  public enum Content: Sendable {
    /// The sender must recheck size/hash before sealing. It streams this URL; there is no per-file cap.
    case file(URL)
    case bytes(Data)
    case none
  }
  public struct Protected: Sendable {
    public let storageClass: CloudStorageClass
    public let content: Content
    public let pathFields: [PathField]
    public let secretRefs: [String]
    /// Additional locked records, e.g. the secret fields removed from a JSON settings document.
    public let secrets: [Secret]
    /// L4a's canonical portable projection; local path spelling does not create a new edit.
    public let normalizedSha256: String?
    public init(storageClass: CloudStorageClass, content: Content, pathFields: [PathField] = [],
                secretRefs: [String] = [], secrets: [Secret] = [], normalizedSha256: String? = nil) {
      self.storageClass = storageClass
      self.content = content
      self.pathFields = pathFields
      self.secretRefs = secretRefs
      self.secrets = secrets
      self.normalizedSha256 = normalizedSha256
    }
  }
  public struct Secret: Sendable {
    public let recordId: String
    public let bytes: Data
    public init(recordId: String, bytes: Data) {
      self.recordId = recordId
      self.bytes = bytes
    }
  }
  public struct Version: Sendable {
    public let id: String
    public let parents: [String]
    public let deviceId: String
    public let modifiedAt: Int64
    /// Only the durable receipt/version owner may supply this. A projection of a published own/imported
    /// version reuses its original entry and is not uploaded as newly edited bytes.
    public let published: ArrivalEntry?
    public init(id: String, parents: [String], deviceId: String, modifiedAt: Int64, published: ArrivalEntry? = nil) {
      self.id = id
      self.parents = parents
      self.deviceId = deviceId
      self.modifiedAt = modifiedAt
      self.published = published
    }
  }
  public struct Ports: Sendable {
    public let disposition: @Sendable (Candidate) throws -> ArrivalLocalDisposition
    public let disk: Disk
    /// Code discovery and key/auth owners classify BEFORE packing; their content is never duplicated
    /// into project-folders. A key is captured below under the secrets class, not dropped.
    public let ownership: @Sendable (PortablePath, Node) throws -> Ownership
    /// Mandatory: the existing secrets/path owners split embedded secrets and translate typed paths.
    /// Returning brain for a known secret path is refused. Unknown classification throws, never omits.
    public let protect: @Sendable (Candidate) throws -> Protected
    /// Durable, account-bound capture. Repeated hash+metadata must replay the exact version, parents,
    /// author and stamp; imported/old own bytes must not be restamped as a fresh edit.
    public let version: @Sendable (String, String, Int64) throws -> Version
    /// Resolve link destinations through L4a without following them during enumeration.
    public let portableLink: @Sendable (URL, String) throws -> PortablePath
    public init(disk: Disk = .local, ownership: @escaping @Sendable (PortablePath, Node) throws -> Ownership,
                protect: @escaping @Sendable (Candidate) throws -> Protected,
                version: @escaping @Sendable (String, String, Int64) throws -> Version,
                portableLink: @escaping @Sendable (URL, String) throws -> PortablePath,
                disposition: @escaping @Sendable (Candidate) throws -> ArrivalLocalDisposition = { _ in .required }) {
      self.disposition = disposition
      self.disk = disk
      self.ownership = ownership
      self.protect = protect
      self.version = version
      self.portableLink = portableLink
    }
  }
  public struct File: Sendable {
    public let entry: ArrivalEntry
    public let content: Content
    /// Local recheck facts; never encoded in a Cloud catalog.
    public let observed: Node
    public let needsUpload: Bool
  }
  public struct Exclusion: Equatable, Sendable {
    public let path: PortablePath
    public let category: String
  }
  public struct Result: Sendable {
    public let sourceId: String
    public let files: [File]
    public let exclusions: [Exclusion]
    public let delegated: [PortablePath]
    public let complete: Bool
    public let declaredKinds: [String]
    /// Paths/content/errors never appear in these reason codes.
    public let failures: [String]
    public func inventory(kind: String) throws -> CloudArrivalCompatibility.Inventory {
      guard complete, declaredKinds.contains(kind) else { throw CloudFailure.unavailable }
      return try CloudArrivalCompatibility.inventory(files.filter { $0.entry.kind == kind }.map(\.entry))
    }
    public func sourceRoot() throws -> String {
      try CloudArrivalCompatibility.parentRoot(declaredKinds.map {
        try .init(id: $0, inventory: inventory(kind: $0))
      })
    }
  }

  public static func scan(root: Root, ports: Ports, brainEpoch: Int, secretsEpoch: Int) -> Result {
    var scan = Scan(root: root, ports: ports, brainEpoch: brainEpoch, secretsEpoch: secretsEpoch)
    return scan.run()
  }
  /// Only an actual owner may exclude generated-looking project work. The legacy entry remains
  /// available for historical callers; live Arrival uses this entry and never guesses from a name.
  public static func scanOwned(root: Root, ports: Ports, brainEpoch: Int, secretsEpoch: Int) -> Result {
    var scan = Scan(root: root, ports: ports, brainEpoch: brainEpoch, secretsEpoch: secretsEpoch, ownershipFirst: true)
    return scan.run()
  }
  public static func rules(root: Root, ports: Ports, brainEpoch: Int, secretsEpoch: Int) -> Result {
    select(scan(root: root, ports: ports, brainEpoch: brainEpoch, secretsEpoch: secretsEpoch), kind: "rules")
  }
  public static func cloudFolder(root: Root, ports: Ports, brainEpoch: Int, secretsEpoch: Int) -> Result {
    guard root.kind == "cloud-folder" else { return failed(root, "wrong_source") }
    return scan(root: root, ports: ports, brainEpoch: brainEpoch, secretsEpoch: secretsEpoch)
  }
  public static func artifacts(root: Root, ports: Ports, brainEpoch: Int, secretsEpoch: Int) -> Result {
    guard root.kind == "artifacts" else { return failed(root, "wrong_source") }
    return scan(root: root, ports: ports, brainEpoch: brainEpoch, secretsEpoch: secretsEpoch)
  }

  /// Call immediately before streaming a new file into the sender. Published replays already have a
  /// durable receipt; their original ciphertext is reused, never re-created from locally projected bytes.
  public static func verify(_ file: File, disk: Disk = .local) throws {
    guard file.needsUpload else { return }
    let bytes: Int64
    let hash: String
    switch file.content {
    case .file(let url):
      let before = try disk.node(url)
      guard before.type == .file else { throw CloudFailure.versionChanged }
      bytes = before.bytes
      hash = try disk.hash(url)
      guard try disk.node(url) == before else { throw CloudFailure.versionChanged }
    case .bytes(let data):
      bytes = Int64(data.count)
      hash = CloudSyncBytes.hash(data)
    case .none:
      bytes = 0
      hash = CloudSyncBytes.hash(Data())
    }
    guard bytes == file.entry.rawBytes.value, hash == file.entry.rawSha256 else { throw CloudFailure.checksumMismatch }
  }

  static func openRegular(_ url: URL) throws -> Int32 {
    let parts = ArrivalNativeSystemPath.path(url.path).split(separator: "/").map(String.init)
    guard let name = parts.last, parts.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\0") }) else {
      throw ArrivalPathFailure.unsafeParent
    }
    var directory = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard directory >= 0 else { throw CloudFailure.unavailable }
    defer { Darwin.close(directory) }
    for part in parts.dropLast() {
      let next = Darwin.openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard next >= 0 else { throw ArrivalPathFailure.unsafeParent }
      Darwin.close(directory)
      directory = next
    }
    let file = Darwin.openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { throw CloudFailure.unavailable }
    return file
  }
  private static func failed(_ root: Root, _ code: String) -> Result {
    .init(sourceId: root.sourceId, files: [], exclusions: [], delegated: [], complete: false, declaredKinds: declared(root), failures: [code])
  }
  private static func declared(_ root: Root) -> [String] {
    root.kind == "project-folders" ? ["project-folders", "rules", "keys"] : [root.kind, "keys"]
  }
  private static func select(_ result: Result, kind: String) -> Result {
    .init(sourceId: result.sourceId, files: result.files.filter { $0.entry.kind == kind || $0.entry.kind == "keys" },
      exclusions: result.exclusions, delegated: result.delegated, complete: result.complete,
      declaredKinds: [kind, "keys"], failures: result.failures)
  }

  public static func isRule(_ segments: [String]) -> Bool {
    guard let first = segments.first else { return false }
    return ["CLAUDE.md", "AGENTS.md", "GEMINI.md"].contains(first)
      || [".claude", ".codex", ".gemini", ".agents"].contains(first)
  }
  public static func knownSecret(_ segments: [String]) -> Bool {
    let lower = segments.map { $0.lowercased() }
    let last = lower.last ?? ""
    return lower.contains(where: { ["credentials", "private_keys", ".ssh"].contains($0) })
      || last == ".env" || last.hasPrefix(".env.") || last.hasPrefix("id_rsa") || last.hasPrefix("id_ed25519")
      || ["pem", "p8", "p12", "pfx", "key", "jks", "keychain-db"].contains((last as NSString).pathExtension)
  }

  /// Binary assets require no text decoder. For JSON settings the caller provides the existing owner's
  /// secret-field classification; values travel as references in brain and as locked bytes in keys.
  public static func splitJSON(_ bytes: Data, recordId: String,
                               isSecret: (String) -> Bool) throws -> Protected {
    let value = try JSONDecoder().decode(CloudValue.self, from: bytes)
    var secrets: [Secret] = []
    func walk(_ value: NativeRPCValue, _ pointer: String) throws -> NativeRPCValue {
      if let fields = value.fields {
        return .object(try fields.map { field in
          let escaped = field.key.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
          let at = pointer + "/" + escaped
          if isSecret(field.key) {
            let id = "secret-" + CloudSyncBytes.hash(Data((recordId + at).utf8))
            secrets.append(.init(recordId: id, bytes: try CloudWire.canonical(CloudValue(field.value))))
            return .init(field.key, .object([.init("secretRef", .string(id))]))
          }
          return .init(field.key, try walk(field.value, at))
        })
      }
      if let elements = value.elements {
        return .array(try elements.enumerated().map { try walk($0.element, pointer + "/" + String($0.offset)) })
      }
      return value
    }
    let publicValue = try walk(value.raw, "")
    return .init(storageClass: .brain, content: .bytes(try CloudWire.canonical(CloudValue(publicValue))),
      secretRefs: secrets.map(\.recordId), secrets: secrets)
  }

  private struct Scan {
    let root: Root
    let ports: Ports
    let brainEpoch: Int
    let secretsEpoch: Int
    var ownershipFirst = false
    var files: [File] = []
    var exclusions: [Exclusion] = []
    var delegated: [PortablePath] = []
    var failures: [String] = []
    var visited = Set<String>()

    mutating func run() -> Result {
      do {
        guard brainEpoch > 0, secretsEpoch > 0 else { throw CloudFailure.invalidRequest }
        // lstat semantics: a missing root, a symlink or a root replaced while scanning is not empty.
        let before = try ports.disk.node(root.local)
        if ownershipFirst, before.type == .file, root.kind == "rules", !root.path.segments.isEmpty {
          try ports.disk.verifyRoot(root.local.deletingLastPathComponent())
          try capture(root.local, path: root.path, relative: [], node: before)
        } else {
          guard before.type == .directory else { throw CloudFailure.unavailable }
          try ports.disk.verifyRoot(root.local)
          try walk(root.local, relative: [])
          try ports.disk.verifyRoot(root.local)
        }
        guard try ports.disk.node(root.local) == before else { throw CloudFailure.versionChanged }
      } catch { failures.append("root_unverified") }
      return .init(sourceId: root.sourceId, files: files, exclusions: exclusions, delegated: delegated,
        complete: failures.isEmpty, declaredKinds: BackendArrivalProjects.declared(root), failures: failures)
    }

    func path(_ relative: [String]) throws -> PortablePath {
      try .init(anchor: root.path.anchor, projectId: root.path.projectId, rootId: root.path.rootId,
        segments: root.path.segments + relative)
    }

    mutating func walk(_ local: URL, relative: [String]) throws {
      try Task.checkCancellation()
      let before = try ports.disk.node(local)
      guard before.type == .directory, visited.insert(before.identity).inserted else { throw CloudFailure.unavailable }
      let names = try ports.disk.children(URL(fileURLWithPath: local.path, isDirectory: true)).sorted()
      guard Set(names).count == names.count, names.allSatisfy(PortablePath.validSegment) else { throw CloudFailure.invalidRequest }
      for name in names {
        do {
          try Task.checkCancellation()
          let parts = relative + [name]
          let portable = try path(parts)
          let url = local.appendingPathComponent(name)
          let node = try ports.disk.node(url)
          if !ownershipFirst, let category = madeHere(name, relative: parts, node: node) {
            exclusions.append(.init(path: portable, category: category))
            continue
          }
          switch try ports.ownership(portable, node) {
          case .code, .delegatedKey, .chat, .otherRoot:
            delegated.append(portable)
            continue
          case .providerAuthentication:
            exclusions.append(.init(path: portable, category: "provider-sign-in"))
            continue
          case .madeHere(let category):
            exclusions.append(.init(path: portable, category: category))
            continue
          case .content, .key: break
          }
          if node.type == .directory {
            try capture(url, path: portable, relative: parts, node: node)
            try walk(url, relative: parts)
          } else if node.type == .file || node.type == .symlink {
            try capture(url, path: portable, relative: parts, node: node)
          } else { throw CloudFailure.unsupportedFormat }
          guard try ports.disk.node(url) == node else { throw CloudFailure.versionChanged }
        } catch is CancellationError { throw CancellationError() }
        catch { failures.append("entry_unverified") }
      }
      guard try ports.disk.node(local) == before else { throw CloudFailure.versionChanged }
    }

    func madeHere(_ name: String, relative: [String], node: Node) -> String? {
      if node.type == .socket { return "runtime" }
      if node.type == .directory {
        if ["node_modules", ".venv", "venv", "Pods"].contains(name) { return "dependencies" }
        if ["DerivedData", ".build", ".next"].contains(name) { return "build" }
        // A skill may ship assets in its own dist/build folder; a name alone below a document/rule
        // subtree is not proof of generated output. The owning build/code adapter classifies those.
        if root.kind == "project-folders", relative.count == 1, ["build", "dist", "out"].contains(name) { return "build" }
        if [".cache", "__pycache__"].contains(name) { return "cache" }
      }
      if name == ".DS_Store" { return "cache" }
      // Package lockfiles are source data; only runtime/editor locks are made on this machine.
      if name == ".DS_Store" || name.hasSuffix(".pid") || name.hasSuffix(".sock")
        || name == ".lock" || name.hasSuffix(".swp") { return "runtime" }
      let sourceLocks = ["yarn.lock", "Cargo.lock", "poetry.lock", "uv.lock", "Pipfile.lock", "Gemfile.lock", "composer.lock", "bun.lock"]
      if name.hasSuffix(".lock") && !sourceLocks.contains(name) { return "runtime" }
      return nil
    }

    mutating func capture(_ local: URL, path: PortablePath, relative: [String], node: Node) throws {
      let ownership = try ports.ownership(path, node)
      let isKey: Bool
      if case .key = ownership { isKey = true } else { isKey = BackendArrivalProjects.knownSecret(relative) }
      let kind = isKey ? "keys" : (root.kind == "project-folders" && BackendArrivalProjects.isRule(relative) ? "rules" : root.kind)
      let candidate = Candidate(root: root, path: path, local: local, node: node, kind: kind)
      guard try ports.disposition(candidate) == .required else { return }
      let protected: Protected
      var linkTarget: PortablePath?
      if node.type == .symlink {
        linkTarget = try ports.portableLink(local, ports.disk.link(local))
        try linkTarget?.validate()
        protected = .init(storageClass: isKey ? .secrets : .brain, content: .none)
      } else if node.type == .directory {
        protected = .init(storageClass: isKey ? .secrets : .brain, content: .none)
      } else { protected = try ports.protect(candidate) }
      if node.type == .file, case .none = protected.content { throw CloudFailure.unavailable }
      guard !isKey || protected.storageClass == .secrets,
            Set(protected.secretRefs) == Set(protected.secrets.map(\.recordId)),
            Set(protected.secrets.map(\.recordId)).count == protected.secrets.count else { throw CloudFailure.invalidRequest }
      let recordId = candidate.recordId
      var payload = NativeRPCValue.object([
        .init("file", try rpc(path)), .init("type", .string(node.type.rawValue)),
        .init("mode", .number(Double(node.mode))), .init("mtime", .number(Double(node.modifiedAt)))
      ])
      if let linkTarget { payload = payload.setting("linkTarget", try rpc(linkTarget)) }
      if kind == "rules" {
        let ext = local.pathExtension.lowercased()
        let format = ["json", "toml"].contains(ext) ? ext : (["sh", "py", "js"].contains(ext) ? "script" : "asset")
        let provider = relative.first.flatMap { [".claude": "claude", ".codex": "codex", ".gemini": "gemini", ".agents": "agents"][$0] } ?? root.provider
        payload = payload.setting("provider", .string(provider))
          .setting("scope", .string(root.profileId != nil ? "profile" : (root.path.anchor == .project ? "project" : "home")))
          .setting("format", .string(["md", "txt"].contains(ext) ? "text" : format))
          .setting("pathFields", try rpc(protected.pathFields))
          .setting("secretRefs", .array(protected.secretRefs.map(NativeRPCValue.string)))
        if let profileId = root.profileId { payload = payload.setting("profileId", .string(profileId)) }
      }
      if kind == "keys" {
        payload = payload.setting("category", .string("file"))
          .setting("format", .string(local.pathExtension)).setting("permissions", .number(Double(node.type == .directory ? 448 : 384)))
          .setting("secretRefs", .array([]))
      }
      if kind == "artifacts" { payload = payload.setting("artifactId", .string(recordId)) }
      if let projectId = path.projectId { payload = payload.setting("projectId", .string(projectId)) }
      try append(recordId: recordId, path: path, kind: kind, payload: payload, protected: protected, node: node)
      for secret in protected.secrets {
        let payload = NativeRPCValue.object([.init("category", .string("file")), .init("file", try rpc(path)),
          .init("format", .string("json")), .init("permissions", .number(384)), .init("secretRefs", .array([]))])
        try append(recordId: secret.recordId, path: path, kind: "keys", payload: payload,
          protected: .init(storageClass: .secrets, content: .bytes(secret.bytes)), node: node)
      }
    }

    mutating func append(recordId: String, path: PortablePath, kind: String, payload: NativeRPCValue,
                         protected: Protected, node: Node) throws {
      let bytes: Int64
      let hash: String
      switch protected.content {
      case .file(let local):
        // A protection owner may supply a sanitized scratch file. It may not make an unchecked live
        // file alias look protected: the bytes actually sent below are the bytes hashed here.
        let before = try ports.disk.node(local)
        guard before.type == .file else { throw CloudFailure.unavailable }
        bytes = before.bytes
        hash = try ports.disk.hash(local)
        guard try ports.disk.node(local) == before else { throw CloudFailure.versionChanged }
      case .bytes(let data):
        bytes = Int64(data.count)
        hash = CloudSyncBytes.hash(data)
      case .none:
        bytes = 0
        hash = CloudSyncBytes.hash(Data())
      }
      try CloudArrivalWire.hash(hash)
      if let normalized = protected.normalizedSha256 { try CloudArrivalWire.hash(normalized) }
      let fingerprint = CloudSyncBytes.hash(try CloudWire.canonical(CloudValue(payload)) + Data((protected.normalizedSha256 ?? hash).utf8))
      let version = try ports.version(recordId, fingerprint, node.modifiedAt)
      if let published = version.published {
        try published.validate()
        guard published.recordId == recordId, published.kind == kind, published.path == path,
              published.versionId == version.id, published.parents == version.parents,
              published.originDeviceId == version.deviceId, published.modifiedAt == version.modifiedAt,
              published.storageClass == protected.storageClass,
              published.removed == nil, published.payload == CloudValue(payload),
              published.rawSha256 == hash || (protected.normalizedSha256 != nil && published.normalizedSha256 == protected.normalizedSha256) else {
          throw CloudFailure.idReused
        }
        files.append(.init(entry: published, content: .none, observed: node, needsUpload: false))
        return
      }
      let entry = try ArrivalEntry(kind: kind, recordId: recordId, projectId: path.projectId, rootId: path.rootId,
        versionId: version.id, parents: version.parents, originDeviceId: version.deviceId, modifiedAt: version.modifiedAt,
        storageClass: protected.storageClass, keyEpoch: protected.storageClass == .brain ? brainEpoch : secretsEpoch,
        platforms: [.macos, .windows, .ios, .android, .web], path: path, payloadType: "td-arrival-file-1",
        payload: CloudValue(payload), rawBytes: ArrivalCounter(bytes), rawSha256: hash,
        normalizedSha256: protected.normalizedSha256, slices: [])
      try entry.validate()
      files.append(.init(entry: entry, content: protected.content, observed: node, needsUpload: true))
    }

    func rpc<T: Encodable>(_ value: T) throws -> NativeRPCValue {
      try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(value)).raw
    }
  }
}
