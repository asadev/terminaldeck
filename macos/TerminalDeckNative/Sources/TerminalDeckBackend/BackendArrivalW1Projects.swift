import CryptoKit
import Darwin
import Foundation
import TerminalDeckNativeCore

/// Account-scoped adapters. Registration, revision custody, marks and keepers stay with their owners.
public enum BackendArrivalW1Projects {
  public static let kinds: Set<String> = ["project-folders", "rules", "cloud-folder", "artifacts"]

  public struct Partition: Hashable, Sendable {
    public let projectId: String?
    public let kind: String
    public init(projectId: String?, kind: String) { self.projectId = projectId
    self.kind = kind }
  }

  public struct Inventory: Sendable {
    public let roots: [BackendArrivalProjects.Root]
    /// Includes explicit empty partitions. A failed registry read must throw, never supply an empty inventory.
    public let coverage: Set<Partition>
    public let projects: [String]
    public init(roots: [BackendArrivalProjects.Root], coverage: Set<Partition>, projects: [String]) throws {
      guard Set(roots.map(\.sourceId)).count == roots.count, Set(projects).count == projects.count,
        coverage.allSatisfy({ kinds.contains($0.kind) && ($0.projectId.map { projects.contains($0) } ?? true) }),
        roots.allSatisfy({ root in
          coverage.contains(.init(projectId: root.path.projectId, kind: root.kind))
            && (root.path.projectId.map { projects.contains($0) } ?? true)
        }) else { throw ArrivalFailure.invalidWire }
      for project in projects { try CloudArrivalWire.stableId(project) }
      self.roots = roots
      self.coverage = coverage
      self.projects = projects
    }
  }

  /// Parsed declarations come from the format owner, including fresh TOML spans on each read.
  public enum Document: Sendable {
    case raw
    case json(CloudValue, [PathField])
    case plist(CloudValue, [PathField])
    case toml(CloudValue, [PathField], [BackendArrivalPaths.FieldSpan])
  }

  public struct Projection: ArrivalPlacementProjectionPort {
    public struct Mapping: Sendable {
      public let paths: BackendArrivalPaths
      public let roots: [BackendArrivalProjects.Root]
      public init(paths: BackendArrivalPaths, roots: [BackendArrivalProjects.Root]) {
        self.paths = paths
        self.roots = roots
      }
    }
    private let resolve: @Sendable () throws -> Mapping
    public var paths: BackendArrivalPaths { get throws { try resolve().paths } }
    public let document: @Sendable (ArrivalEntry, Data) throws -> Document
    public init(paths: BackendArrivalPaths, roots: [BackendArrivalProjects.Root], document: @escaping @Sendable (ArrivalEntry, Data) throws -> Document) {
      self.resolve = { Mapping(paths: paths, roots: roots) }
      self.document = document
    }
    public init(resolve: @escaping @Sendable () throws -> Mapping,
      document: @escaping @Sendable (ArrivalEntry, Data) throws -> Document) {
      self.resolve = resolve
      self.document = document
    }
    public func destination(entry: ArrivalEntry) throws -> ArrivalPlacementDestination {
      try entry.validate()
      let mapping = try resolve()
      let paths = mapping.paths
      let roots = mapping.roots
      guard kinds.contains(entry.kind), entry.payloadType == "td-arrival-file-1", entry.removed == nil,
        let path = entry.path, !path.segments.isEmpty, entry.projectId == path.projectId, entry.rootId == path.rootId,
        roots.contains(where: { root in
          root.path.anchor == path.anchor && root.path.projectId == path.projectId && root.path.rootId == path.rootId
            && path.segments.starts(with: root.path.segments)
            && (root.kind == entry.kind || (root.kind == "project-folders" && entry.kind == "rules"))
        }),
        let anchor = paths.anchors.first(where: {
          $0.identity.anchor == path.anchor && $0.identity.projectId == path.projectId && $0.identity.rootId == path.rootId
        }) else { throw ArrivalReceiveFailure.unsupportedPlacement }
      let declared = try CloudWire.decode(PortablePath.self, from: CloudWire.canonical(CloudValue(entry.payload.raw["file"])))
      guard declared == path else { throw ArrivalReceiveFailure.unsafePath }
      let managedLeaf = entry.payload.raw["type"].string == "symlink" || BackendArrivalOrdinaryFileRestore.owner != nil
      let checked = managedLeaf
        ? try PortablePath(anchor: path.anchor, projectId: path.projectId, rootId: path.rootId, segments: Array(path.segments.dropLast())) : path
      _ = try paths.project(checked)
      let mode = entry.payload.raw["mode"].number ?? 384
      guard mode >= 0, mode <= 4095, mode.rounded() == mode else { throw ArrivalFailure.invalidWire }
      return .init(root: URL(fileURLWithPath: anchor.localPath, isDirectory: true), segments: path.segments,
        mode: entry.storageClass == .secrets ? 0o600 : UInt16(Int(mode) & 0o777))
    }
    public func project(entry: ArrivalEntry, original: Read, write: Write) throws {
      if entry.normalizedSha256 == nil {
        var offset: Int64 = 0
        while offset < entry.rawBytes.value {
          let bytes = try original(offset, Int(min(Int64(CloudArrivalBundle.readBufferBytes), entry.rawBytes.value - offset)))
          guard !bytes.isEmpty, Int64(bytes.count) <= entry.rawBytes.value - offset else { throw ArrivalFailure.invalidLayout }
          try write(offset, bytes)
          offset += Int64(bytes.count)
        }
        return
      }
      let bytes = try all(original)
      let result = try written(entry, bytes: bytes)
      try write(0, result.bytes)
    }
    public func normalizedHash(entry: ArrivalEntry, read: Read) throws -> String {
      let bytes = try all(read)
      let paths = try self.paths
      switch try document(entry, bytes) {
      case .raw: return CloudSyncBytes.hash(bytes)
      case .json(let value, let fields), .plist(let value, let fields), .toml(let value, let fields, _):
        return try CloudSyncBytes.hash(CloudWire.canonical(paths.fields(value, declarations: fields, normalized: true)))
      }
    }
    /// Normalizing an original may replace its old machine's path spelling. Readback must
    /// first prove that the bytes on THIS machine contain the format owner's projected values.
    func normalizedReadbackHash(entry: ArrivalEntry, read: Read) throws -> String {
      let bytes = try all(read), paths = try self.paths
      let value: CloudValue
      let fields: [PathField]
      switch try document(entry, bytes) {
      case .raw: throw ArrivalPathFailure.invalidField
      case .json(let parsed, let declarations), .plist(let parsed, let declarations), .toml(let parsed, let declarations, _):
        value = parsed; fields = declarations
      }
      guard try paths.fields(value, declarations: fields) == value else { throw ArrivalReceiveFailure.ownerVerification }
      return try CloudSyncBytes.hash(CloudWire.canonical(paths.fields(value, declarations: fields, normalized: true)))
    }

    /// Reopen the actual destination through directory descriptors. For projected documents
    /// the format owner parses those reopened bytes, independently of the projection input.
    public func verifyPlaced(entry: ArrivalEntry, destination: URL, directoryChildrenChanged: Bool = false) throws -> Bool {
      let shape = try BackendArrivalProjects.ordinaryShape(entry)
      let plan = try self.destination(entry: entry)
      guard destination.standardizedFileURL.path == plan.segments.reduce(plan.root, { $0.appendingPathComponent($1) }).standardizedFileURL.path,
        let leaf = plan.segments.last else { throw ArrivalReceiveFailure.unsafePath }
      let root = try Files.Directory(plan.root, create: false)
      let parent = try root.child(Array(plan.segments.dropLast()), create: false)
      guard let before = try parent.info(leaf) else { return false }
      let expected: mode_t
      switch shape.type {
      case .file: expected = S_IFREG
      case .directory: expected = S_IFDIR
      case .symlink: expected = S_IFLNK
      case .socket, .other: throw ArrivalReceiveFailure.unsupportedPlacement
      }
      guard before.st_mode & S_IFMT == expected else { return false }
      let modified = Int64(before.st_mtimespec.tv_sec) * 1000 + Int64(before.st_mtimespec.tv_nsec) / 1_000_000
      guard shape.type == .symlink || before.st_mode & 0o777 == mode_t(plan.mode),
        (shape.type == .directory && directoryChildrenChanged) || modified == shape.modifiedAt else { return false }
      switch shape.type {
      case .file:
        let input = try parent.file(leaf, flags: O_RDONLY)
        defer { close(input) }
        if let normalized = entry.normalizedSha256 {
          guard try normalizedReadbackHash(entry: entry, read: { try Files.Directory.read(input, offset: $0, maximum: $1) }) == normalized else { return false }
        } else {
          let digest = try Files.Directory.digest(input)
          guard digest.bytes == entry.rawBytes.value, digest.hash == entry.rawSha256 else { return false }
        }
      case .symlink:
        guard let source = entry.path, let target = shape.linkTarget,
          case .ready(let relative) = try paths.relativeLink(from: source, to: target),
          try parent.link(leaf) == relative else { return false }
      case .directory: break
      case .socket, .other: throw ArrivalReceiveFailure.unsupportedPlacement
      }
      guard let after = try parent.info(leaf) else { return false }
      return before.st_dev == after.st_dev && before.st_ino == after.st_ino && before.st_size == after.st_size
        && before.st_mode == after.st_mode && before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec
        && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
        && before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec && before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
    }

    private func written(_ entry: ArrivalEntry, bytes: Data) throws -> BackendArrivalPaths.WrittenDocument {
      let paths = try self.paths
      switch try document(entry, bytes) {
      case .raw: throw ArrivalPathFailure.invalidField
      case .json(let value, let fields): return try paths.writeJSON(original: bytes, value: value, pathFields: fields)
      case .plist(let value, let fields): return try paths.writePlist(original: bytes, value: value, pathFields: fields)
      case .toml(let value, let fields, let spans): return try paths.writeTOML(original: bytes, value: value, pathFields: fields, spans: spans)
      }
    }
    private func all(_ read: Read) throws -> Data {
      var result = Data()
      while true {
        try Task.checkCancellation()
        let bytes = try read(Int64(result.count), CloudArrivalBundle.readBufferBytes)
        guard bytes.count <= CloudArrivalBundle.readBufferBytes else { throw ArrivalFailure.invalidLayout }
        if bytes.isEmpty { return result }
        result.append(bytes)
      }
    }
  }

  /// A mandatory existing writer lease, shared with edits and active sessions. The retain callback
  /// must durably keep the replaced version before rename; it is not a second keeper.
  public struct Owner: ArrivalPlacementOwnerPort {
    public typealias Lease = @Sendable (ArrivalEntry, URL, () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt
    public let lease: Lease
    public let retain: @Sendable (ArrivalEntry, URL) throws -> Void
    public let verifyPlaced: @Sendable (ArrivalEntry, URL) throws -> Bool
    public init(lease: @escaping Lease, retain: @escaping @Sendable (ArrivalEntry, URL) throws -> Void,
      verify: @escaping @Sendable (ArrivalEntry, URL) throws -> Bool) {
      self.lease = lease
      self.retain = retain
      self.verifyPlaced = verify
    }
    public func withExclusivePlacement(entry: ArrivalEntry, destination: URL,
      operation: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
      try lease(entry, destination, operation)
    }
    public func verify(entry: ArrivalEntry, destination: URL) throws -> Bool { try verifyPlaced(entry, destination) }
  }

  public struct Ports: Sendable {
    public let inventory: @Sendable () async throws -> Inventory
    public let scan: BackendArrivalProjects.Ports
    /// Actual revision/protection owner lease; mutation authority is checked inside this lease.
    public let captureLease: @Sendable (String, () throws -> Void) throws -> Void
    public let projection: Projection
    public let owner: Owner
    public let disposition: @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition
    /// Feeds ALL delegated key/code facts and explicit coverage to the common catalog/proof owner.
    public let captured: @Sendable (Inventory, [BackendArrivalProjects.Result]) async throws -> Void
    public let catalog: @Sendable (ArrivalVerifiedIndex, ArrivalReceiveResult?) async throws -> Void
    public let observe: @Sendable (@escaping @Sendable (String) -> Void) async throws -> (@Sendable () async -> Void)
    public let event: @Sendable (String) async throws -> Void
    /// Existing required-file/hook owner: regenerates this instance's endpoint and waits for readiness.
    public let beforeLocalSession: @Sendable () async throws -> Void
    /// Stable reason only, routed to the existing unavailable/progress owner without paths or errors.
    public let sourceFailure: @Sendable (String) async -> Void
    public let manual: BackendArrivalComposition.ManualAccess
    public let tools: @Sendable (BackendDeckToolsAppAccess) async throws -> [BackendDeckToolsDefinition]
    public let action: @Sendable (ArrivalPageAction, NativeRPCContext?) async throws -> Bool
    public let onStop: @Sendable () async -> Void
    public let attachment: CloudArrivalWriteLifetime?
    public init(inventory: @escaping @Sendable () async throws -> Inventory, scan: BackendArrivalProjects.Ports,
      captureLease: @escaping @Sendable (String, () throws -> Void) throws -> Void,
      projection: Projection, owner: Owner,
      disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition,
      captured: @escaping @Sendable (Inventory, [BackendArrivalProjects.Result]) async throws -> Void,
      catalog: @escaping @Sendable (ArrivalVerifiedIndex, ArrivalReceiveResult?) async throws -> Void,
      observe: @escaping @Sendable (@escaping @Sendable (String) -> Void) async throws -> (@Sendable () async -> Void),
      event: @escaping @Sendable (String) async throws -> Void,
      beforeLocalSession: @escaping @Sendable () async throws -> Void,
      sourceFailure: @escaping @Sendable (String) async -> Void,
      manual: BackendArrivalComposition.ManualAccess,
      tools: @escaping @Sendable (BackendDeckToolsAppAccess) async throws -> [BackendDeckToolsDefinition],
      action: @escaping @Sendable (ArrivalPageAction, NativeRPCContext?) async throws -> Bool,
      onStop: @escaping @Sendable () async -> Void = {}, attachment: CloudArrivalWriteLifetime? = nil) {
      self.inventory = inventory
      self.scan = scan
      self.captureLease = captureLease
      self.projection = projection
      self.owner = owner
      self.disposition = disposition
      self.captured = captured
      self.catalog = catalog
      self.observe = observe
      self.event = event
      self.beforeLocalSession = beforeLocalSession
      self.sourceFailure = sourceFailure
      self.manual = manual
      self.tools = tools
      self.action = action
      self.onStop = onStop
      self.attachment = attachment
    }
  }

  public static func attachment(context: BackendArrivalComposition.AttachmentContext, ports: Ports) -> BackendArrivalComposition.Attachment {
    let adapter = Adapter(context: context, ports: ports)
    return adapter.attachment
  }

  public actor Adapter: ArrivalSourcePort, ArrivalPlacementPort {
    private let context: BackendArrivalComposition.AttachmentContext
    private let ports: Ports
    private let placement: Files
    private let active: CloudArrivalWriteLifetime
    private var stopped = false
    private var starting = false
    private var detach: (@Sendable () async -> Void)?
    private var capturedFiles: [String: BackendArrivalProjects.File] = [:]
    private var known: [String: ArrivalEntry] = [:]
    private var readStamps: [String: BackendArrivalProjects.Node] = [:]
    private var observations: [UUID: Task<Void, Never>] = [:]

    public init(context: BackendArrivalComposition.AttachmentContext, ports: Ports) {
      self.context = context
      self.ports = ports
      let active = ports.attachment ?? CloudArrivalWriteLifetime()
      self.active = active
      placement = Files(subject: context.subject, scratch: context.directory.appendingPathComponent("w1-files", isDirectory: true),
        projection: ports.projection, owner: ports.owner, lifetime: context.lifetime, active: active)
    }
    public nonisolated var attachment: BackendArrivalComposition.Attachment {
      .init(id: "w1", sourceKinds: kinds, placementKinds: kinds,
        source: self, placement: self,
        disposition: { try await self.disposition($0) }, start: { try await self.start() },
        event: { try await self.event($0) }, catalog: { try await self.catalog($0, $1) },
        beforeLocalSession: { try await self.beforeLocalSession() },
        action: { try await self.action($0, $1) }, manual: .init(
          owners: { try await self.manualOwners() }, contents: { try await self.manualContents() },
          open: { try await self.manualOpen($0, $1) }, useVersion: { try await self.manualUse($0, $1) }),
        tools: { try await self.tools($0) }, stop: { await self.stop() })
    }
    private func check() async throws {
      guard !stopped else { throw CancellationError() }
      try active.check()
      try await context.check()
      try active.check()
      guard !stopped else { throw CancellationError() }
    }
    public func projects() async throws -> [String] {
      try await check()
      let inventory = try await ports.inventory()
      try await check()
      return inventory.projects
    }
    public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
      try await check()
      guard kinds.contains(kind) else { throw ArrivalFailure.unavailable }
      let inventory = try await ports.inventory()
      try await check()
      let requested = Partition(projectId: projectId, kind: kind)
      guard inventory.coverage.contains(requested) else { throw ArrivalReceiveFailure.incompleteScan }
      var results: [BackendArrivalProjects.Result] = []
      let matching = inventory.roots.filter { root in
        root.path.projectId == projectId && (root.kind == kind || (root.kind == "project-folders" && kind == "rules"))
      }
      for root in matching {
        try await check()
        let scan = ports.scan, lease = ports.captureLease, lifetime = context.lifetime, active = active
        let guarded = BackendArrivalProjects.Ports(disk: scan.disk, ownership: { path, node in
          if let name = path.segments.last, Files.isPrivateStaging(name) { return .madeHere("arrival-staging") }
          let relative = path.segments.dropFirst(root.path.segments.count)
          let local = relative.reduce(root.local) { $0.appendingPathComponent($1) }.standardizedFileURL.resolvingSymlinksInPath().path
          let parent = root.local.standardizedFileURL.resolvingSymlinksInPath().path
          if inventory.roots.contains(where: { nested in
            let child = nested.local.standardizedFileURL.resolvingSymlinksInPath().path
            return nested.sourceId != root.sourceId && child.hasPrefix(parent + "/") && (local == child || local.hasPrefix(child + "/"))
          }) { return .otherRoot }
          return try scan.ownership(path, node)
        },
          protect: { candidate in
            try scan.protect(candidate)
          }, version: { record, fingerprint, stamp in
            try scan.version(record, fingerprint, stamp)
          }, portableLink: scan.portableLink, disposition: scan.disposition)
        let brainEpoch = context.capabilities.unlock.brainEpoch, secretsEpoch = context.capabilities.unlock.epoch
        let result = try Self.capture(id: root.sourceId, lease: lease, lifetime: lifetime, active: active) {
          BackendArrivalProjects.scanOwned(root: root, ports: guarded, brainEpoch: brainEpoch, secretsEpoch: secretsEpoch)
        }
        results.append(result)
      }
      try await check()
      // No absence, failed root or shorter scan becomes delete authority. Common publication owns CAS/union.
      var entries = known.filter { $0.value.kind == kind && $0.value.projectId == projectId }
      var nextFiles: [String: BackendArrivalProjects.File] = [:]
      for result in results {
        for file in result.files where file.entry.kind == kind {
          guard nextFiles[file.entry.recordId] == nil else { throw ArrivalFailure.invalidWire }
          nextFiles[file.entry.recordId] = file
          entries[file.entry.recordId] = file.entry
        }
      }
      try await ports.captured(inventory, results)
      try await check()
      capturedFiles.merge(nextFiles) { _, fresh in fresh }
      let rows = Rows(entries.values.sorted { $0.recordId < $1.recordId }, context: context, active: active)
      return .init(scanComplete: results.allSatisfy(\.complete),
        entries: AsyncThrowingStream(unfolding: { try await rows.next() }))
    }
    private nonisolated static func capture<T>(id: String,
      lease: @Sendable (String, () throws -> Void) throws -> Void,
      lifetime: CloudArrivalWriteLifetime, active: CloudArrivalWriteLifetime, operation: () throws -> T) throws -> T {
      // The stored lease invokes its operation synchronously. This checked scope lets
      // Swift distinguish that call from a reentrant capture of a nonescaping parameter.
      try withoutActuallyEscaping(operation) { operation in
        var result: T?
        try lease(id) { result = try BackendArrivalB1FileAuthority.withMutation(account: lifetime, attachment: active, operation: operation) }
        guard let result else { throw ArrivalReceiveFailure.ownerVerification }
        return result
      }
    }
    public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
      try await check()
      guard kinds.contains(entry.kind), maximumBytes > 0, maximumBytes <= CloudArrivalBundle.readBufferBytes,
        offset.value <= entry.rawBytes.value, let file = capturedFiles[entry.recordId], file.needsUpload, file.entry == entry,
        try await ports.disposition(entry) == .required else { throw ArrivalFailure.unavailable }
      try await check()
      if offset.value == entry.rawBytes.value { return Data() }
      let amount = Int(min(Int64(maximumBytes), entry.rawBytes.value - offset.value))
      let bytes: Data
      switch file.content {
      case .bytes(let data): bytes = data.subdata(in: Int(offset.value)..<(Int(offset.value) + amount))
      case .file(let url):
        let id = entry.recordId + ":" + entry.versionId
        if readStamps[id] == nil {
          try BackendArrivalProjects.verify(file, disk: ports.scan.disk)
          readStamps[id] = try ports.scan.disk.node(url)
        }
        guard try ports.scan.disk.node(url) == readStamps[id] else { throw CloudFailure.versionChanged }
        bytes = try Files.readFile(url, offset: offset.value, maximum: amount)
        guard try ports.scan.disk.node(url) == readStamps[id] else { throw CloudFailure.versionChanged }
        if offset.value + Int64(bytes.count) == entry.rawBytes.value {
          try BackendArrivalProjects.verify(file, disk: ports.scan.disk)
          readStamps[id] = nil
        }
      case .none: throw ArrivalFailure.unavailable
      }
      guard bytes.count == amount else { throw ArrivalReceiveFailure.incompleteScan }
      try await check()
      return bytes
    }
    /// The keeper delegates here to use this attachment's SAME placer and Engine content.
    /// A missing G73 binding refuses before opening any historical material.
    public func restoreHistorical(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
      destination: URL, files: BackendArrivalB1FileAuthority) async throws -> ArrivalPlacementReceipt {
      try await check()
      let content = try await context.engine.arrivalContent()
      let stage = try await context.engine.arrivalReceiveStage()
      try await check()
      let owner = BackendArrivalOrdinaryFileRestore.Owner(account: context.lifetime, check: { try await self.check() }, files: files,
        placement: placement, content: .init(content), stage: stage, active: active)
      return try await BackendArrivalOrdinaryFileRestore.$owner.withValue(owner) {
        try await BackendArrivalOrdinaryFileRestore.restore(entry: entry, original: original,
          destination: destination, files: files, stage: stage, lifetime: context.lifetime)
      }
    }

    public func disposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition? {
      try await check()
      guard kinds.contains(entry.kind) else { return nil }
      let result = try await ports.disposition(entry)
      try await check()
      return result
    }
    public func stage(entry: ArrivalEntry) async throws {
      try await required(entry)
      try await placement.stage(entry: entry)
      try await check()
    }
    public func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
      try await required(entry)
      try await placement.write(entry: entry, offset: offset, bytes: bytes)
      try await check()
    }
    public func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      try await required(entry)
      let receipt = try await placement.verifyAndCommit(entry: entry)
      try await check()
      return receipt
    }
    public func abandon(entry: ArrivalEntry) async throws {
      try await check()
      try await placement.abandon(entry: entry)
      try await check()
    }
    private func required(_ entry: ArrivalEntry) async throws {
      try await check()
      guard kinds.contains(entry.kind), entry.removed == nil, try await ports.disposition(entry) == .required else {
        throw ArrivalReceiveFailure.ownerBusy
      }
      try await check()
    }
    public func catalog(_ index: ArrivalVerifiedIndex, _ result: ArrivalReceiveResult?) async throws {
      try await check()
      guard index.scanComplete else { throw ArrivalReceiveFailure.incompleteScan }
      if let result {
        for entry in index.entries where kinds.contains(entry.kind) && entry.payload.raw["type"].string == "directory" && entry.removed == nil {
          guard let path = entry.path else { throw ArrivalReceiveFailure.unsafePath }
          let children = index.entries.filter { candidate in
            guard candidate.removed == nil, let child = candidate.path else { return false }
            return child.anchor == path.anchor && child.projectId == path.projectId && child.rootId == path.rootId
              && child.segments.starts(with: path.segments)
          }
          if children.allSatisfy({ child in result.receipts.contains(where: { $0.recordId == child.recordId && $0.versionId == child.versionId && $0.rawSha256 == child.rawSha256 }) }) {
            try await placement.finalizeDirectory(entry)
          }
        }
      }
      try await ports.catalog(index, result)
      try await check()
      if let project = index.projectId { known = known.filter { $0.value.projectId != project } }
      else { known.removeAll() }
      for entry in index.entries where kinds.contains(entry.kind) { known[entry.recordId] = entry }
    }
    public func start() async throws {
      try await check()
      guard detach == nil, !starting else { return }
      starting = true
      defer { starting = false }
      let stream = AsyncStream<String>.makeStream()
      let remove = try await ports.observe { kind in
        if kinds.contains(kind) { stream.continuation.yield(kind) }
      }
      do {
        try await check()
        detach = { stream.continuation.finish()
        await remove() }
        let id = UUID()
        observations[id] = Task { [weak self, context] in
          for await kind in stream.stream {
            do {
              try Task.checkCancellation()
              guard let self else { break }
              try await self.check()
              await context.engine.sourceChanged(kind)
            } catch is CancellationError { break }
            catch { await self?.sourceUnavailable() }
          }
          await self?.finished(id)
        }
      }
      catch { await remove()
      throw error }
    }
    private func sourceUnavailable() async {
      guard !stopped else { return }
      await ports.sourceFailure("source-events-unavailable")
    }
    private func finished(_ id: UUID) { observations[id] = nil }
    public func event(_ type: String) async throws { try await check()
    try await ports.event(type)
    try await check() }
    public func beforeLocalSession() async throws {
      try await check()
      try await ports.beforeLocalSession()
      try await check()
    }
    public func action(_ action: ArrivalPageAction, _ rpc: NativeRPCContext?) async throws -> Bool {
      try await check()
      guard case .retry(let kind, _) = action, let kind, kinds.contains(kind) else { return false }
      let handled = try await ports.action(action, rpc)
      try await check()
      return handled
    }
    public func tools(_ access: BackendDeckToolsAppAccess) async throws -> [BackendDeckToolsDefinition] {
      try await check()
      let result = try await ports.tools(access)
      try await check()
      return result.map { definition in
        BackendDeckToolsDefinition(spec: definition, title: definition.title, index: definition.index,
          aliases: definition.aliases, audience: definition.audience,
          keyIndex: definition.keyIndex, keyGrant: definition.keyGrant) { caller, arguments in
          try await self.check()
          let reply = try await definition.handler(caller, arguments)
          try await self.check()
          return reply
        }
      }
    }
    private func manualOwners() async throws -> [String: any CloudDeleteOwning] {
      try await check()
      let result = try await ports.manual.owners()
      try await check()
      return result
    }
    private func manualContents() async throws -> [BackendCloudContents.Item] {
      try await check()
      let result = try await ports.manual.contents()
      try await check()
      return result
    }
    private func manualOpen(_ id: String, _ version: String?) async throws -> Data? {
      try await check()
      let result = try await ports.manual.open(id, version)
      try await check()
      return result
    }
    private func manualUse(_ id: String, _ version: String) async throws {
      try await check()
      try await ports.manual.useVersion(id, version)
      try await check()
    }
    public func stop() async {
      guard !stopped else { return }
      stopped = true
      active.invalidate()
      let remove = detach
      detach = nil
      let pending = Array(observations.values)
      observations.removeAll()
      for task in pending { task.cancel() }
      await remove?()
      await ports.onStop()
      for task in pending { await task.value }
      capturedFiles.removeAll()
      known.removeAll()
      readStamps.removeAll()
    }
  }

  private actor Rows {
    private let rows: [ArrivalEntry]
    private let context: BackendArrivalComposition.AttachmentContext
    private let active: CloudArrivalWriteLifetime
    private var offset = 0
    init(_ rows: [ArrivalEntry], context: BackendArrivalComposition.AttachmentContext, active: CloudArrivalWriteLifetime) {
      self.rows = rows
      self.context = context
      self.active = active
    }
    func next() async throws -> ArrivalEntry? {
      try active.check()
      try await context.check()
      try active.check()
      guard offset < rows.count else { return nil }
      let row = rows[offset]
      offset += 1
      return row
    }
  }

  /// Synchronous filesystem mutations execute inside BOTH lifetime locks and the actual edit/session
  /// lease. Private staging never creates a project parent; destination traversal starts only at commit.
  public actor Files: ArrivalPlacementPort {
    struct Journal: Codable {
      let entryHash: String
      var preparedHash: String?
      var committed: Bool
      var historyEntry: ArrivalEntry? = nil
      var original: ArrivalPinnedRangeStage.Original? = nil
      var authored: Bool? = nil
      var removal: Removal? = nil
    }
    struct Removal: Codable, Equatable {
      let original: ArrivalEntry
      let body: ArrivalPinnedRangeStage.Original
      let generation: ArrivalCounter
      let committedAt: Int64
    }
    private let subject: String
    private let scratch: URL
    private let projection: Projection
    private let owner: Owner
    private let lifetime: CloudArrivalWriteLifetime
    private let active: CloudArrivalWriteLifetime
    private let freeBytes: CloudArrivalPlacement.FreeBytes
    public init(subject: String, scratch: URL, projection: Projection, owner: Owner,
      lifetime: CloudArrivalWriteLifetime, active: CloudArrivalWriteLifetime,
      freeBytes: @escaping CloudArrivalPlacement.FreeBytes = CloudArrivalPlacement.availableBytes) {
      self.freeBytes = freeBytes
      self.subject = subject
      self.scratch = scratch
      self.projection = projection
      self.owner = owner
      self.lifetime = lifetime
      self.active = active
    }
    public nonisolated static func isPrivateStaging(_ name: String) -> Bool {
      let prefix = ".td-arrival-w1-"
      guard name.hasPrefix(prefix) else { return false }
      let hash = name.dropFirst(prefix.count)
      return hash.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private func receipt(_ entry: ArrivalEntry) -> ArrivalPlacementReceipt {
      .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
    }
    private func key(_ entry: ArrivalEntry) throws -> String {
      try CloudArrivalWire.uuid(subject)
      return try CloudSyncBytes.hash(Data(subject.utf8) + CloudWire.canonical(entry))
    }
    private func mutate(_ entry: ArrivalEntry, operation: (ArrivalPlacementDestination, URL) throws -> Void) throws {
      try Task.checkCancellation()
      let plan = try projection.destination(entry: entry)
      let destination = plan.segments.reduce(plan.root) { $0.appendingPathComponent($1) }
      var executed = false
      _ = try owner.withExclusivePlacement(entry: entry, destination: destination) {
        try BackendArrivalB1FileAuthority.withMutation(account: lifetime, attachment: active) {
            let current = try projection.destination(entry: entry)
            guard current.root.path == plan.root.path, current.segments == plan.segments, current.mode == plan.mode else {
              throw ArrivalReceiveFailure.ownerBusy
            }
            try operation(current, destination)
            executed = true
            return receipt(entry)
        }
      }
      guard executed else { throw ArrivalReceiveFailure.ownerVerification }
    }
    func requireDestination(_ entry: ArrivalEntry, destination: URL) throws {
      try mutate(entry) { plan, current in
        guard current.standardizedFileURL.path == destination.standardizedFileURL.path,
          !plan.segments.isEmpty else { throw ArrivalReceiveFailure.unsafePath }
      }
    }
    func prepareHistory(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) throws {
      try mutate(entry) { _, _ in
        _ = try BackendArrivalProjects.ordinaryShape(entry)
        guard entry.rawSha256 == original.rawSha256, entry.rawBytes.value == original.rawBytes,
          entry.storageClass == original.storageClass, entry.keyEpoch == original.keyEpoch else { throw ArrivalFailure.identityMismatch }
        let directory = try Directory(scratch, create: false), id = try key(entry)
        guard var journal = try directory.journal(id), journal.entryHash == id else { throw ArrivalReceiveFailure.journalConflict }
        if let held = journal.historyEntry, held != entry { throw CloudFailure.idReused }
        if let held = journal.original, held != original { throw CloudFailure.idReused }
        journal.historyEntry = entry
        journal.original = original
        try directory.save(journal, id: id)
      }
    }
    func historyAuthored(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original) throws {
      try mutate(entry) { _, _ in
        let directory = try Directory(scratch, create: false), id = try key(entry)
        guard var journal = try directory.journal(id), journal.committed,
          journal.historyEntry == entry, journal.original == original else { throw ArrivalReceiveFailure.journalConflict }
        journal.authored = true
        try directory.save(journal, id: id)
      }
    }
    /// The keeper consumes these exact pointers on restart before acknowledging publication.
    /// No AI/tool route calls this method or receives the raw store's handles.
    func pendingHistory(allowBin: Bool) throws -> [(ArrivalEntry, ArrivalPinnedRangeStage.Original, Bool, Bool)] {
      guard allowBin else { throw BackendArrivalW8Delete.Failure.manualOnly }
      try lifetime.check(); try active.check()
      let directory = try Directory(scratch, create: false)
      return try directory.names().sorted().compactMap { name in
        guard name.hasSuffix(".json") else { return nil }
        let id = String(name.dropLast(5))
        guard BackendCloudVersionKeeper.isSha(id), let journal = try directory.journal(id),
          let entry = journal.historyEntry, let original = journal.original else { return nil }
        guard try key(entry) == id else { throw ArrivalReceiveFailure.journalConflict }
        return (entry, original, journal.committed, journal.authored == true)
      }
    }
    /// Physical half of the keeper's verified removal transaction. The owning keeper has
    /// already retained the exact original/body and accepted publication in its existing DB.
    /// Children are removed by their own entries first; rmdir never recursively removes data.
    func removeHistorical(removed: ArrivalEntry, original: ArrivalEntry,
      body: ArrivalPinnedRangeStage.Original, verified: ArrivalVerifiedIndex) throws -> ArrivalPlacementReceipt {
      guard verified.isForAccount(subject), let publication = verified.publication, verified.scanComplete,
        publication.generation == verified.generation, let committedAt = publication.committedAt, committedAt > 0,
        verified.entries.contains(removed), removed.removed != nil,
        removed.parents.contains(original.versionId), removed.recordId == original.recordId,
        removed.kind == original.kind, removed.path == original.path, original.removed == nil,
        body.rawSha256 == original.rawSha256, body.rawBytes == original.rawBytes.value,
        body.storageClass == original.storageClass, body.keyEpoch == original.keyEpoch else {
        throw BackendArrivalW8Delete.Failure.invalidHistory
      }
      let intent = try BackendArrivalW8Delete.intent(removed)
      guard let signedIntent = publication.deleteIntent, signedIntent.group == intent.group,
        signedIntent.mac == publication.createdBy else { throw BackendArrivalW8Delete.Failure.invalidHistory }
      try BackendArrivalW8Delete.PendingPublication(entries: verified.entries.filter { $0.removed?.group == intent.group }, intent: signedIntent).validate()
      let shape = try BackendArrivalProjects.ordinaryShape(original)
      try mutate(original) { plan, destination in
        let staging = try Directory(scratch, create: true), id = try key(removed)
        let removal = Removal(original: original, body: body, generation: publication.generation, committedAt: committedAt)
        var journal = try staging.journal(id) ?? Journal(entryHash: id, preparedHash: nil, committed: false)
        guard journal.entryHash == id, journal.removal == nil || journal.removal == removal else { throw CloudFailure.idReused }
        let root = try Directory(plan.root, create: false)
        guard let parent = try root.existingChild(Array(plan.segments.dropLast())) else {
          journal.removal = removal
          journal.committed = true
          try staging.save(journal, id: id)
          return
        }
        guard let name = plan.segments.last else { throw ArrivalReceiveFailure.unsafePath }
        if journal.committed {
          if intent.scope == .everywhere, try parent.info(name) != nil { throw BackendArrivalW8Delete.Failure.changed }
          return
        }
        if journal.removal == nil {
          if try parent.info(name) != nil {
            guard try projection.verifyPlaced(entry: original, destination: destination, directoryChildrenChanged: true) else {
              throw BackendArrivalW8Delete.Failure.changed
            }
            try owner.retain(original, destination)
          }
          journal.removal = removal
          try staging.save(journal, id: id)
        }
        if intent.scope == .everywhere, try parent.info(name) != nil {
          guard try projection.verifyPlaced(entry: original, destination: destination, directoryChildrenChanged: true) else {
            throw BackendArrivalW8Delete.Failure.changed
          }
          let flags: Int32 = shape.type == .directory ? AT_REMOVEDIR : 0
          guard unlinkat(parent.fd, name, flags) == 0 else { throw Directory.failure() }
          try Directory.sync(parent.fd)
          guard try parent.info(name) == nil else { throw ArrivalReceiveFailure.ownerVerification }
        }
        journal.committed = true
        try staging.save(journal, id: id)
      }
      return receipt(removed)
    }

    public func stage(entry: ArrivalEntry) throws {
      try mutate(entry) { _, _ in
        let directory = try Directory(scratch, create: true)
        let id = try key(entry)
        if let held = try directory.journal(id) {
          guard held.entryHash == id else { throw ArrivalReceiveFailure.journalConflict }
          return
        }
        let free = try freeBytes(scratch)
        guard free >= entry.rawBytes.value else { throw ArrivalReceiveFailure.diskShortage(neededBytes: entry.rawBytes.value - max(0, free)) }
        // With no journal, a raw file can only be an interrupted staging creation for this identity.
        let fd = try directory.file(id + ".raw", flags: O_CREAT | O_TRUNC | O_RDWR)
        defer { close(fd) }
        try Directory.sync(fd)
        try directory.save(.init(entryHash: id, preparedHash: nil, committed: false), id: id)
      }
    }
    public func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) throws {
      try mutate(entry) { _, _ in
        let directory = try Directory(scratch, create: false), id = try key(entry)
        guard let journal = try directory.journal(id), journal.entryHash == id,
          offset.value <= entry.rawBytes.value, Int64(bytes.count) <= entry.rawBytes.value - offset.value else {
          throw ArrivalReceiveFailure.journalConflict
        }
        guard journal.preparedHash == nil else { return }
        let fd = try directory.file(id + ".raw", flags: O_RDWR)
        defer { close(fd) }
        try Directory.write(fd, offset: offset.value, bytes: bytes)
        try Directory.sync(fd)
      }
    }
    public func verifyAndCommit(entry: ArrivalEntry) throws -> ArrivalPlacementReceipt {
      try mutate(entry) { plan, destination in
        _ = try BackendArrivalProjects.ordinaryShape(entry)
        let staging = try Directory(scratch, create: false), id = try key(entry)
        guard var journal = try staging.journal(id), journal.entryHash == id else { throw ArrivalReceiveFailure.journalConflict }
        let raw = try staging.file(id + ".raw", flags: O_RDONLY)
        defer { close(raw) }
        let original = try Directory.digest(raw)
        guard original.bytes == entry.rawBytes.value, original.hash == entry.rawSha256 else { throw ArrivalFailure.checksumMismatch }
        if let normalized = entry.normalizedSha256 {
          guard try projection.normalizedHash(entry: entry, read: { try Directory.read(raw, offset: $0, maximum: $1) }) == normalized else {
            throw ArrivalFailure.checksumMismatch
          }
        }
        // A missing drive or registered root stays unavailable. Only descendants may be created.
        let registered = try Directory(plan.root, create: false)
        let parent = try registered.child(Array(plan.segments.dropLast()), create: true)
        let leaf = destination.lastPathComponent
        let type = entry.payload.raw["type"].string
        if journal.committed {
          guard try projection.verifyPlaced(entry: entry, destination: destination),
            try owner.verify(entry: entry, destination: destination) else { throw ArrivalReceiveFailure.ownerVerification }
          if type == "file" { guard try parent.hash(leaf) == journal.preparedHash else { throw ArrivalReceiveFailure.ownerVerification } }
          return
        }
        if type == "file", let prepared = journal.preparedHash,
          (try parent.existingHash(leaf)) == prepared, try projection.verifyPlaced(entry: entry, destination: destination),
          try owner.verify(entry: entry, destination: destination) {
          journal.committed = true
          try staging.save(journal, id: id)
          return
        }
        if type != "file", journal.preparedHash != nil,
          try projection.verifyPlaced(entry: entry, destination: destination),
          try owner.verify(entry: entry, destination: destination) {
          journal.committed = true
          try staging.save(journal, id: id)
          return
        }
        let temp = ".td-arrival-w1-" + id
        guard unlinkat(parent.fd, temp, 0) == 0 || errno == ENOENT else { throw Directory.failure() }
        defer { unlinkat(parent.fd, temp, 0) }
        switch type {
        case "file":
          let projected = try parent.file(temp, flags: O_CREAT | O_EXCL | O_RDWR)
          defer { close(projected) }
          try projection.project(entry: entry, original: { try Directory.read(raw, offset: $0, maximum: $1) },
            write: { try Directory.write(projected, offset: $0, bytes: $1) })
          if let normalized = entry.normalizedSha256 {
            guard try projection.normalizedReadbackHash(entry: entry, read: { try Directory.read(projected, offset: $0, maximum: $1) }) == normalized else {
              throw ArrivalFailure.checksumMismatch
            }
          }
          try Directory.metadata(projected, mode: plan.mode, modified: try modified(entry))
          try Directory.sync(projected)
          let projectedHash = try Directory.digest(projected).hash
          if let prepared = journal.preparedHash, prepared != projectedHash { throw ArrivalReceiveFailure.journalConflict }
          journal.preparedHash = projectedHash
          try staging.save(journal, id: id)
          // The keeper owns ancestry/newest-change checks and durable loser retention under this lease.
          try owner.retain(entry, destination)
          try parent.prepareReplacement(leaf, incoming: .file)
          guard renameat(parent.fd, temp, parent.fd, leaf) == 0 else { throw Directory.failure() }
        case "directory":
          guard entry.rawBytes.value == 0, entry.normalizedSha256 == nil else { throw ArrivalFailure.invalidWire }
          try owner.retain(entry, destination)
          journal.preparedHash = id
          try staging.save(journal, id: id)
          try parent.prepareReplacement(leaf, incoming: .directory)
          if mkdirat(parent.fd, leaf, mode_t(plan.mode)) != 0, errno != EEXIST { throw Directory.failure() }
          let child = openat(parent.fd, leaf, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
          guard child >= 0 else { throw ArrivalReceiveFailure.unsafePath }
          defer { close(child) }
          try Directory.metadata(child, mode: plan.mode, modified: try modified(entry))
          try Directory.sync(child)
        case "symlink":
          guard entry.rawBytes.value == 0, entry.normalizedSha256 == nil, let path = entry.path else { throw ArrivalFailure.invalidWire }
          let target = try CloudWire.decode(PortablePath.self, from: CloudWire.canonical(CloudValue(entry.payload.raw["linkTarget"])))
          guard case .ready(let relative) = try projection.paths.relativeLink(from: path, to: target) else { throw ArrivalReceiveFailure.unsafePath }
          guard symlinkat(relative, parent.fd, temp) == 0 else { throw Directory.failure() }
          let stamp = try modified(entry)
          var times = [timespec(tv_sec: Int(stamp / 1000), tv_nsec: Int(stamp % 1000) * 1_000_000), timespec(tv_sec: Int(stamp / 1000), tv_nsec: Int(stamp % 1000) * 1_000_000)]
          guard times.withUnsafeMutableBufferPointer({ utimensat(parent.fd, temp, $0.baseAddress, AT_SYMLINK_NOFOLLOW) }) == 0 else { throw Directory.failure() }
          try owner.retain(entry, destination)
          journal.preparedHash = id
          try staging.save(journal, id: id)
          try parent.prepareReplacement(leaf, incoming: .symlink)
          guard renameat(parent.fd, temp, parent.fd, leaf) == 0 else { throw Directory.failure() }
        default: throw ArrivalReceiveFailure.unsupportedPlacement
        }
        try Directory.sync(parent.fd)
        guard try projection.verifyPlaced(entry: entry, destination: destination),
            try owner.verify(entry: entry, destination: destination) else { throw ArrivalReceiveFailure.ownerVerification }
        journal.committed = true
        try staging.save(journal, id: id)
      }
      return receipt(entry)
    }
    public func finalizeDirectory(_ entry: ArrivalEntry) throws {
      guard entry.payload.raw["type"].string == "directory" else { throw ArrivalFailure.invalidWire }
      try mutate(entry) { plan, _ in
        let registered = try Directory(plan.root, create: false)
        let child = try registered.child(plan.segments, create: false)
        try Directory.metadata(child.fd, mode: plan.mode, modified: try modified(entry))
        try Directory.sync(child.fd)
        guard try owner.verify(entry: entry, destination: plan.segments.reduce(plan.root, { $0.appendingPathComponent($1) })) else {
          throw ArrivalReceiveFailure.ownerVerification
        }
      }
    }
    private func modified(_ entry: ArrivalEntry) throws -> Int64 {
      guard entry.payload.raw.has("mtime") else { return entry.modifiedAt }
      guard let number = entry.payload.raw["mtime"].number, let value = Int64(exactly: number) else { throw ArrivalFailure.invalidWire }
      try CloudArrivalWire.integer(value)
      return value
    }
    public func abandon(entry: ArrivalEntry) throws {
      try mutate(entry) { _, _ in
        let directory = try Directory(scratch, create: false), id = try key(entry)
        if let journal = try directory.journal(id), journal.historyEntry != nil || journal.removal != nil {
          throw ArrivalReceiveFailure.journalConflict
        }
        for suffix in [".raw", ".json"] {
          guard unlinkat(directory.fd, id + suffix, 0) == 0 || errno == ENOENT else { throw Directory.failure() }
        }
        try Directory.sync(directory.fd)
      }
    }
    public static func readFile(_ url: URL, offset: Int64, maximum: Int) throws -> Data {
      let parent = try Directory(url.deletingLastPathComponent(), create: false)
      let fd = try parent.file(url.lastPathComponent, flags: O_RDONLY)
      defer { close(fd) }
      return try Directory.read(fd, offset: offset, maximum: maximum)
    }

    final class Directory {
      let fd: Int32
      init(_ url: URL, create: Bool) throws {
        guard url.isFileURL, url.path.hasPrefix("/") else { throw ArrivalReceiveFailure.unsafePath }
        let parts = ArrivalNativeSystemPath.path(url.path).split(separator: "/").map(String.init)
        guard parts.allSatisfy(PortablePath.validSegment) else { throw ArrivalReceiveFailure.unsafePath }
        var handle = open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard handle >= 0 else { throw Self.failure() }
        do {
          for part in parts {
            if create {
              if mkdirat(handle, part, 0o700) == 0 { try Self.sync(handle) }
              else if errno != EEXIST { throw Self.failure() }
            }
            let next = openat(handle, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw errno == ELOOP || errno == ENOTDIR ? ArrivalReceiveFailure.unsafePath : Self.failure() }
            close(handle)
            handle = next
          }
          fd = handle
        } catch { close(handle)
        throw error }
      }
      private init(handle: Int32) { fd = handle }
      deinit { close(fd) }
      func child(_ segments: [String], create: Bool) throws -> Directory {
        guard segments.allSatisfy(PortablePath.validSegment) else { throw ArrivalReceiveFailure.unsafePath }
        var handle = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard handle >= 0 else { throw Self.failure() }
        do {
          for part in segments {
            if create {
              if mkdirat(handle, part, 0o700) == 0 { try Self.sync(handle) }
              else if errno != EEXIST { throw Self.failure() }
            }
            let next = openat(handle, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw errno == ELOOP || errno == ENOTDIR ? ArrivalReceiveFailure.unsafePath : Self.failure() }
            close(handle)
            handle = next
          }
          return Directory(handle: handle)
        } catch { close(handle)
        throw error }
      }
      func existingChild(_ segments: [String]) throws -> Directory? {
        guard segments.allSatisfy(PortablePath.validSegment) else { throw ArrivalReceiveFailure.unsafePath }
        var handle = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard handle >= 0 else { throw Self.failure() }
        do {
          for part in segments {
            let next = openat(handle, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT { close(handle); return nil }
            guard next >= 0 else { throw errno == ELOOP || errno == ENOTDIR ? ArrivalReceiveFailure.unsafePath : Self.failure() }
            close(handle); handle = next
          }
          return Directory(handle: handle)
        } catch { close(handle); throw error }
      }
      func file(_ name: String, flags: Int32) throws -> Int32 {
        guard PortablePath.validSegment(name) else { throw ArrivalReceiveFailure.unsafePath }
        let result = openat(fd, name, (flags & ~O_TRUNC) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard result >= 0 else { throw Self.failure() }
        var info = stat()
        guard fstat(result, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
          close(result)
          throw ArrivalReceiveFailure.unsafePath
        }
        if flags & O_TRUNC != 0, ftruncate(result, 0) != 0 {
          close(result)
          throw Self.failure()
        }
        return result
      }
      func journal(_ id: String) throws -> Journal? {
        var info = stat()
        guard fstatat(fd, id + ".json", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
          if errno == ENOENT { return nil }
          throw Self.failure()
        }
        let input = try file(id + ".json", flags: O_RDONLY)
        defer { close(input) }
        guard info.st_size >= 0, info.st_size <= Int64(Int.max) else { throw ArrivalReceiveFailure.journalConflict }
        var bytes = Data(), offset: Int64 = 0
        while offset < info.st_size {
          let part = try Self.read(input, offset: offset, maximum: Int(min(Int64(CloudArrivalBundle.readBufferBytes), info.st_size - offset)))
          guard !part.isEmpty else { throw ArrivalReceiveFailure.journalConflict }
          bytes.append(part); offset += Int64(part.count)
        }
        return try JSONDecoder().decode(Journal.self, from: bytes)
      }
      func save(_ journal: Journal, id: String) throws {
        let name = id + "." + UUID().uuidString.lowercased() + ".tmp"
        let output = try file(name, flags: O_WRONLY | O_CREAT | O_EXCL)
        defer { close(output)
        unlinkat(fd, name, 0) }
        try Self.write(output, offset: 0, bytes: JSONEncoder().encode(journal))
        try Self.sync(output)
        guard renameat(fd, name, fd, id + ".json") == 0 else { throw Self.failure() }
        try Self.sync(fd)
      }
      func names() throws -> [String] {
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { throw Self.failure() }
        guard let stream = fdopendir(copy) else { close(copy); throw Self.failure() }
        defer { closedir(stream) }
        rewinddir(stream)
        errno = 0
        var result: [String] = []
        while let entry = readdir(stream) {
          let count = Int(entry.pointee.d_namlen)
          let name = withUnsafeBytes(of: entry.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
          guard let name else { throw ArrivalReceiveFailure.unsafePath }
          if name != ".", name != ".." { result.append(name) }
        }
        guard errno == 0 else { throw Self.failure() }
        return result
      }
      /// The keeper has already retained the losing shape and the preparation is durable.
      /// Only an EMPTY directory can change shape; its children each require their own owner.
      func prepareReplacement(_ name: String, incoming: BackendArrivalProjects.NodeType) throws {
        guard let held = try info(name) else { return }
        let type = held.st_mode & S_IFMT
        let remove: Int32?
        if type == S_IFDIR, incoming != .directory { remove = AT_REMOVEDIR }
        else if incoming == .directory, type == S_IFREG || type == S_IFLNK { remove = 0 }
        else { remove = nil }
        if let remove {
          guard unlinkat(fd, name, remove) == 0 else { throw Self.failure() }
          try Self.sync(fd)
        }
      }
      func existingRegularHash(_ name: String) throws -> String? {
        guard let held = try info(name), held.st_mode & S_IFMT == S_IFREG else { return nil }
        return try hash(name)
      }
      func info(_ name: String) throws -> stat? {
        guard PortablePath.validSegment(name) else { throw ArrivalReceiveFailure.unsafePath }
        var result = stat()
        guard fstatat(fd, name, &result, AT_SYMLINK_NOFOLLOW) == 0 else {
          if errno == ENOENT { return nil }
          throw Self.failure()
        }
        return result
      }
      func link(_ name: String) throws -> String {
        guard let before = try info(name), before.st_mode & S_IFMT == S_IFLNK,
          before.st_size >= 0, before.st_size < Int64(Int.max) else { throw ArrivalReceiveFailure.unsafePath }
        var bytes = [UInt8](repeating: 0, count: Int(before.st_size) + 1)
        let count = bytes.withUnsafeMutableBytes { readlinkat(fd, name, $0.baseAddress, $0.count) }
        guard count >= 0, count < bytes.count, let result = String(bytes: bytes.prefix(count), encoding: .utf8) else {
          throw ArrivalReceiveFailure.ownerVerification
        }
        return result
      }
      func existingHash(_ name: String) throws -> String? {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
          if errno == ENOENT { return nil }
          throw Self.failure()
        }
        return try hash(name)
      }
      func hash(_ name: String) throws -> String {
        let input = try file(name, flags: O_RDONLY)
        defer { close(input) }
        return try Self.digest(input).hash
      }
      static func metadata(_ fd: Int32, mode: UInt16, modified: Int64) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, fchmod(fd, mode_t(mode)) == 0 else { throw failure() }
        var times = [info.st_atimespec,
          timespec(tv_sec: Int(modified / 1000), tv_nsec: Int(modified % 1000) * 1_000_000)]
        guard futimens(fd, &times) == 0 else { throw failure() }
      }
      static func sync(_ fd: Int32) throws {
        while fsync(fd) != 0 { if errno != EINTR { throw failure() } }
      }
      static func read(_ fd: Int32, offset: Int64, maximum: Int) throws -> Data {
        guard offset >= 0, maximum >= 0, maximum <= CloudArrivalBundle.readBufferBytes else { throw ArrivalFailure.invalidLayout }
        var bytes = Data(count: maximum)
        var count: Int
        repeat { count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(offset)) } } while count < 0 && errno == EINTR
        guard count >= 0 else { throw failure() }
        bytes.count = count
        return bytes
      }
      static func write(_ fd: Int32, offset: Int64, bytes: Data) throws {
        guard offset >= 0, offset <= Int64.max - Int64(bytes.count) else { throw ArrivalFailure.invalidLayout }
        try bytes.withUnsafeBytes { buffer in
          var written = 0
          while written < buffer.count {
            let count = pwrite(fd, buffer.baseAddress?.advanced(by: written), buffer.count - written, off_t(offset + Int64(written)))
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw failure() }
            written += count
          }
        }
      }
      static func digest(_ fd: Int32) throws -> (bytes: Int64, hash: String) {
        var digest = SHA256(), offset: Int64 = 0
        while true {
          let chunk = try read(fd, offset: offset, maximum: CloudArrivalBundle.readBufferBytes)
          if chunk.isEmpty { break }
          digest.update(data: chunk)
          offset += Int64(chunk.count)
        }
        return (offset, digest.finalize().map { String(format: "%02x", $0) }.joined())
      }
      static func failure() -> ArrivalReceiveFailure {
        errno == ENOSPC || errno == EDQUOT ? .diskShortage(neededBytes: 1) : .diskIO
      }
    }
  }
}

// The registry actor is the existing writer lease. Its root-id assignment and persistence must
// finish within the same account authority; a task-local value alone cannot guard this legacy writer.
extension BackendPROJRegistry {
  public func arrivalW1RegisteredRoots(lifetime: CloudArrivalWriteLifetime) throws
    -> (projects: [PROJProject], roots: [CloudBrainProjectRoot]) {
    try lifetime.withMutation { (try cloudLeanProjects(), try cloudProjectRoots()) }
  }
}

extension BackendArrivalW1Projects {
  /// Current-only MCP reads/actions. The distinct port has no keeper, version or Bin capability.
  public enum Tools {
    public struct Scope: Equatable, Sendable {
      public let account: String
      public let grantRevision: String
      public let projects: Set<String>
      public let accountWide: Bool
      public let folders: [String]?
      public let providers: Set<String>?
      public init(account: String, grantRevision: String, projects: Set<String>, accountWide: Bool,
        folders: [String]? = nil, providers: Set<String>? = nil) {
        self.account = account
        self.grantRevision = grantRevision
        self.projects = projects
        self.accountWide = accountWide
        self.folders = folders; self.providers = providers
      }
    }
    public struct Row: Sendable {
      public let projectId: String?
      public let kind: String
      public let name: String
      public let state: String
      public init(projectId: String?, kind: String, name: String, state: String) {
        self.projectId = projectId
        self.kind = kind
        self.name = name
        self.state = state
      }
    }
    public struct Ports: Sendable {
      public let subject: String
      public let scope: @Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> Scope
      public let rows: @Sendable (Scope, String?) async throws -> [Row]
      public let retry: @Sendable (Scope, String?, String?) async throws -> Void
      public init(subject: String, scope: @escaping @Sendable (BackendMCPCallContext, NativeRPCValue) async throws -> Scope,
        rows: @escaping @Sendable (Scope, String?) async throws -> [Row],
        retry: @escaping @Sendable (Scope, String?, String?) async throws -> Void) {
        self.subject = subject
        self.scope = scope
        self.rows = rows
        self.retry = retry
      }
    }
    public static let ids: Set<String> = ["cloud.arrival.files.list", "cloud.arrival.files.retry"]
    public static func definitions(access: BackendDeckToolsAppAccess, ports: Ports) throws -> [BackendDeckToolsDefinition] {
      try ids.sorted().map { id in
        let changing = id == "cloud.arrival.files.retry"
        let spec = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"),
          description: changing ? "Retry current project, instruction, Cloud-folder or artifact arrival." : "Read current file arrival within your project access.",
          inputSchema: .object([.init("type", .string("object")), .init("properties", .object([
            .init("project", .object([.init("type", .string("string")), .init("minLength", .number(1))])),
            .init("kind", .object([.init("type", .string("string")), .init("enum", .array(kinds.sorted().map(NativeRPCValue.string)))]))
          ])), .init("additionalProperties", .bool(false))]), tier: changing ? .act : .read)
        return BackendDeckToolsDefinition(spec: spec, title: changing ? "Retry file arrival" : "File arrival") { caller, args in
          guard !caller.cancellation.isCancelled else { throw CancellationError() }
          guard caller.allowedTools.contains(spec.id) || caller.allowedTools.contains(spec.wireName),
            caller.allowedTiers.contains(spec.tier) else { throw ArrivalFailure.unavailable }
          guard let fields = args.fields, Set(fields.map(\.key)).count == fields.count,
            fields.allSatisfy({ ["project", "kind"].contains($0.key) && $0.value.string?.isEmpty == false }),
            args["kind"].string.map({ kinds.contains($0) }) ?? true else { throw ArrivalFailure.invalidWire }
          try BackendDeckCoreCatalogueSchema.check(tool: spec, arguments: args)
          _ = try await access.caller(caller)
          let scope = try await ports.scope(caller, args)
          guard scope.account == ports.subject, !scope.account.isEmpty, !scope.grantRevision.isEmpty,
            args["project"].string.map({ scope.projects.contains($0) }) ?? scope.accountWide else { throw ArrivalFailure.unavailable }
          try await access.authorize(caller, spec.id, args, spec.tier, changing ? "Retry file arrival" : "Read file arrival", changing)
          guard !caller.cancellation.isCancelled, try await ports.scope(caller, args) == scope else { throw CancellationError() }
          let value: NativeRPCValue
          if changing {
            try await ports.retry(scope, args["kind"].string, args["project"].string)
            value = .object([.init("requested", .bool(true))])
          } else {
            let rows = try await ports.rows(scope, args["kind"].string)
            guard rows.allSatisfy({ row in
              kinds.contains(row.kind) && (row.projectId.map { scope.projects.contains($0) } ?? scope.accountWide)
                && (args["project"].string == nil || row.projectId == args["project"].string)
                && (args["kind"].string == nil || row.kind == args["kind"].string)
            }) else { throw ArrivalFailure.unavailable }
            value = .object([.init("items", .array(rows.map { row in
              .object([.init("name", .string(row.name)), .init("kind", .string(row.kind)), .init("state", .string(row.state))])
            }))])
          }
          guard !caller.cancellation.isCancelled, try await ports.scope(caller, args) == scope else { throw CancellationError() }
          try await access.record(caller, spec.id, args, .object([.init("ok", .bool(true))]))
          return .value(value)
        }
      }
    }
  }
}
