import Foundation
import CryptoKit
import TerminalDeckNativeCore

/// A child is a current signed repository, never a URL to fetch or an old retained generation.
/// The only production entry is called inside W2's existing transitive repository reservation.
public enum BackendArrivalVerifiedChildRepository {
  public enum Failure: Error, Equatable, Sendable {
    case unavailable, notCurrent, missingChild, wrongChild, invalidMember, changed, unreserved
  }

  /// Supplied by the retained Code graph and the account Engine. Construction does no IO.
  public struct Owners: Sendable {
    public let ranges: BackendArrivalOriginalContent
    public let keeper: any BackendArrivalCodeKeeping
    public init(ranges: BackendArrivalOriginalContent, keeper: any BackendArrivalCodeKeeping) {
      self.ranges = ranges
      self.keeper = keeper
    }
  }

  public static func restore(_ entry: ArrivalEntry, index: ArrivalVerifiedIndex,
    destination: URL, authority: BackendArrivalW2Code.Authority,
    ranges: BackendArrivalOriginalContent) async throws -> ArrivalGitRestoreResult {
    guard let request = Request.current else { throw Failure.unreserved }
    try request.require(entry: entry, index: index, destination: destination, authority: authority)
    guard request.ranges === ranges else { throw Failure.changed }
    let result = try await request.perform()
    try request.require(entry: entry, index: index, destination: destination, authority: authority)
    try ArrivalGitRestoreAuthority.withMutation {
      try validateResult(result, entry: entry, plan: request.plan, destination: request.publishedDestination,
        disposition: ArrivalGitRestoreAuthority.localDisposition)
    }
    return result
  }

  // Closures let the owner-bound tests inject synthetic range/keeper ports. Production binds
  // these once to G05/G12; neither a second cache nor a second code keeper is constructed here.
  struct Content: Sendable {
    let retain: @Sendable (ArrivalEntry, @escaping CloudArrivalBundle.Read) async throws -> ArrivalPinnedRangeStage.Original
    let read: @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data
    let keep: @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void
    init(_ owners: Owners) {
      retain = { entry, read in try await owners.ranges.retain(entry: entry, read: read) }
      self.read = { original, offset, maximum in try await owners.ranges.read(original, offset: offset, maximumBytes: maximum) }
      keep = { entry, material in try await owners.keeper.retainOriginal(entry, material: material) }
    }
    init(retain: @escaping @Sendable (ArrivalEntry, @escaping CloudArrivalBundle.Read) async throws -> ArrivalPinnedRangeStage.Original,
      read: @escaping @Sendable (ArrivalPinnedRangeStage.Original, Int64, Int) async throws -> Data,
      keep: @escaping @Sendable (ArrivalEntry, ArrivalPinnedRangeStage.Original) async throws -> Void) {
      self.retain = retain
      self.read = read
      self.keep = keep
    }
  }

  struct Node: Sendable {
    let entry: ArrivalEntry
    let capture: ArrivalGitCaptureResult
    let original: ArrivalPinnedRangeStage.Original
  }

  struct Link: Sendable {
    let parent: String
    let child: CloudArrivalRepositoryFacts.Submodule
    let recordId: String
  }

  struct Plan: Sendable {
    let subject: String
    let index: ArrivalVerifiedIndex
    let parent: String
    let nodes: [String: Node]
    let links: [Link]
    let roots: [PortablePath]

    func child(_ child: CloudArrivalRepositoryFacts.Submodule, parent: String) throws -> Node {
      guard links.contains(where: { $0.parent == parent && $0.child == child }),
        let node = nodes[BackendArrivalW2Code.recordId(repoId: child.repoId)],
        node.capture.facts.worktrees.contains(where: { $0.path == child.path && $0.head.oid == child.oid }) else { throw Failure.wrongChild }
      return node
    }

    func primary(_ node: Node) throws -> CloudArrivalRepositoryFacts.Worktree {
      let references = links.filter { $0.recordId == node.entry.recordId }.sorted { $0.child.path.template < $1.child.path.template }
      guard let first = references.first,
        let tree = node.capture.facts.worktrees.first(where: { $0.path == first.child.path && $0.head.oid == first.child.oid }) else { throw Failure.wrongChild }
      return tree
    }

    func require(index: ArrivalVerifiedIndex, entry: ArrivalEntry) throws {
      guard index.isForAccount(subject), sameIndex(self.index, index),
        nodes[entry.recordId]?.entry == entry, index.entries.contains(entry) else { throw Failure.notCurrent }
    }
  }

  /// No roots are materialized while walking. Even excluded child roots join the true parent's
  /// reservation, so an exclusion cannot be cleared concurrently with the parent's final rename.
  static func prepare(entry: ArrivalEntry, capture: ArrivalGitCaptureResult,
    index: ArrivalVerifiedIndex, subject: String, content: Content,
    parts: any ArrivalReceivePartPort, root: @escaping @Sendable (Int) async throws -> Data,
    check: @escaping @Sendable () async throws -> Void,
    disposition: @escaping @Sendable (ArrivalEntry) async throws -> ArrivalLocalDisposition,
    fileDisposition: @escaping @Sendable (PortablePath) throws -> ArrivalLocalDisposition) async throws -> Plan {
    try await check()
    guard index.isForAccount(subject), index.scanComplete, index.generation.value > 0,
      let members = index.members, index.publication != nil,
      index.entries.contains(entry), entry.removed == nil else { throw Failure.notCurrent }
    let current = index.entries.filter { $0.kind == "code" && $0.payloadType == BackendArrivalW2Code.payloadType && $0.removed == nil }
    guard Set(current.map(\.recordId)).count == current.count,
      Set(members.map(\.bundleId)).count == members.count else { throw Failure.notCurrent }
    let entries = Dictionary(uniqueKeysWithValues: current.map { ($0.recordId, $0) })
    guard entries[entry.recordId] == entry else { throw Failure.notCurrent }
    var pending: [(ArrivalEntry, ArrivalGitCaptureResult?)] = [(entry, capture)]
    var nodes: [String: Node] = [:]
    var links: [Link] = []
    var roots: Set<PortablePath> = []
    while let (next, expected) = pending.popLast() {
      try await check()
      if nodes[next.recordId] != nil { continue }
      guard try await disposition(next) == .required,
        try fileDisposition(try requiredPath(next)) == .required else { throw BackendArrivalCodeFailure.unavailable }
      let outer = try CloudArrivalGitRestore.metadataFile(next)
      try await verifyMembers(outer, entry: next, members: members, subject: subject, parts: parts, check: check)
      let original = try await content.retain(next) { offset, maximum in
        try await BackendArrivalW2Code.read(file: outer, offset: offset, maximum: maximum,
          account: subject, projectId: try requiredProject(next), epoch: next.keyEpoch,
          members: members, parts: parts, root: root, check: check)
      }
      try validate(original, entry: next)
      var bytes = Data()
      var offset: Int64 = 0
      var digest = SHA256()
      while offset < original.rawBytes {
        try await check()
        guard try await disposition(next) == .required,
          try fileDisposition(try requiredPath(next)) == .required else { throw BackendArrivalCodeFailure.unavailable }
        let maximum = Int(min(Int64(CloudArrivalBundle.readBufferBytes), original.rawBytes - offset))
        let block = try await content.read(original, offset, maximum)
        guard !block.isEmpty, block.count <= maximum else { throw ArrivalFailure.invalidLayout }
        bytes.append(block)
        digest.update(data: block)
        offset += Int64(block.count)
      }
      guard hex(digest.finalize()) == next.rawSha256 else { throw ArrivalFailure.checksumMismatch }
      let decoded = try BackendArrivalW2Code.decode(bytes, entry: next)
      if let expected, decoded != expected { throw Failure.changed }
      try CloudArrivalGitRestore.validateSnapshot(decoded)
      try await check()
      let node = Node(entry: next, capture: decoded, original: original)
      nodes[next.recordId] = node
      roots.formUnion([decoded.facts.path] + decoded.facts.worktrees.map(\.path))
      for file in decoded.files {
        try await verifyMembers(file, entry: next, members: members, subject: subject, parts: parts, check: check)
      }
      let children = decoded.facts.submodules
      guard Set(children.map(\.path)).count == children.count else { throw Failure.wrongChild }
      for child in children {
        roots.insert(child.path)
        guard child.repoId != decoded.facts.repoId,
          let selected = entries[BackendArrivalW2Code.recordId(repoId: child.repoId)],
          selected.projectId == next.projectId else { throw Failure.missingChild }
        // The parent's exact signed gitlink and the independently signed current child must agree.
        guard decoded.facts.worktrees.contains(where: { tree in
          guard let relative = relative(child.path, in: tree.path) else { return false }
          return tree.indexEntries.contains { $0.path == relative && $0.mode == "160000" && $0.stage == 0 && $0.oid == child.oid }
        }), !decoded.facts.worktrees.flatMap(\.files).contains(where: { within($0.path, child.path) }) else { throw Failure.wrongChild }
        guard selected.recordId != entry.recordId,
          !links.contains(where: { $0.child.path == child.path }) else { throw Failure.wrongChild }
        links.append(.init(parent: next.recordId, child: child, recordId: selected.recordId))
        if try fileDisposition(child.path) != .required { continue }
        guard try await disposition(selected) == .required else { throw BackendArrivalCodeFailure.unavailable }
        pending.append((selected, nil))
      }
    }
    for link in links {
      guard let node = nodes[link.recordId] else {
        guard try fileDisposition(link.child.path) != .required else { throw Failure.missingChild }
        continue
      }
      guard node.capture.facts.worktrees.contains(where: { $0.path == link.child.path && $0.head.oid == link.child.oid }),
        node.capture.facts.objectFormat == nodes[link.parent]?.capture.facts.objectFormat else { throw Failure.wrongChild }
    }
    var incoming = Dictionary(uniqueKeysWithValues: nodes.keys.map { ($0, 0) })
    for link in links where nodes[link.recordId] != nil { incoming[link.recordId, default: 0] += 1 }
    var ready = incoming.filter { $0.value == 0 }.map(\.key)
    var visited = 0
    while let id = ready.popLast() {
      visited += 1
      for link in links where link.parent == id && nodes[link.recordId] != nil {
        incoming[link.recordId, default: 0] -= 1
        if incoming[link.recordId] == 0 { ready.append(link.recordId) }
      }
    }
    guard visited == nodes.count else { throw Failure.wrongChild }
    try await check()
    return .init(subject: subject, index: index, parent: entry.recordId, nodes: nodes, links: links,
      roots: roots.sorted { $0.template < $1.template })
  }

  static func retain(_ plan: Plan, content: Content, authority: BackendArrivalW2Code.Authority,
    check: @escaping @Sendable () async throws -> Void) async throws {
    for id in plan.nodes.keys.sorted() {
      guard let node = plan.nodes[id] else { throw Failure.changed }
      try await check()
      try authority.check()
      try validate(node.original, entry: node.entry)
      try await content.keep(node.entry, node.original)
      try await check()
      try authority.check()
    }
  }

  struct Session: Sendable {
    let plan: Plan
    let owners: Owners
    let authority: BackendArrivalW2Code.Authority
    let ports: ArrivalGitRestorePorts
    let journal: CloudArrivalGitRestoreJournal
    let authorName: @Sendable (String) async throws -> String
    let check: @Sendable () async throws -> Void
    @TaskLocal static var current: Session?

    func restoreChild(_ request: ArrivalGitRestoreNestedRequest, parent: String) async throws -> ArrivalGitRestoreResult {
      try await check()
      try authority.check()
      let node = try plan.child(request.child, parent: parent)
      try plan.require(index: plan.index, entry: node.entry)
      let relative = try relativeSuffix(request.destination, in: request.currentParent)
      let published = relative.reduce(request.publishedParent) { $0.appendingPathComponent($1) }
      let bound = Request(entry: node.entry, plan: plan, destination: request.destination,
        publishedDestination: published, authority: authority, ranges: owners.ranges) {
        try await materialize(node, request: request)
      }
      return try await Request.$current.withValue(bound) {
        try await BackendArrivalVerifiedChildRepository.restore(node.entry, index: plan.index,
          destination: request.destination, authority: authority, ranges: owners.ranges)
      }
    }

    private func materialize(_ node: Node, request: ArrivalGitRestoreNestedRequest) async throws -> ArrivalGitRestoreResult {
      try await BackendArrivalVerifiedChildRepository.materialize(node, request: request, plan: plan,
        ports: ports, journal: journal, authorName: authorName, check: check, childRead: childRead,
        nested: { nested in try await restoreChild(nested, parent: node.entry.recordId) })
    }

    // W2 installs the account's existing authenticated part/cache reader, not a child network stack.
    let childRead: @Sendable (Node, ArrivalGitCaptureFile, Int64, Int) async throws -> Data
  }

  static func materialize(_ node: Node, request: ArrivalGitRestoreNestedRequest, plan: Plan,
    ports: ArrivalGitRestorePorts, journal: CloudArrivalGitRestoreJournal,
    authorName: @Sendable (String) async throws -> String,
    check: @escaping @Sendable () async throws -> Void,
    childRead: @escaping @Sendable (Node, ArrivalGitCaptureFile, Int64, Int) async throws -> Data,
    nested: @escaping @Sendable (ArrivalGitRestoreNestedRequest) async throws -> ArrivalGitRestoreResult) async throws -> ArrivalGitRestoreResult {
      try plan.require(index: plan.index, entry: node.entry)
      guard node.capture.facts.worktrees.contains(where: { $0.path == request.child.path && $0.head.oid == request.child.oid }) else { throw Failure.wrongChild }
      let primary = try plan.primary(node)
      let name = try await authorName(node.entry.originDeviceId)
      guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.unavailable }
      try await check()
      let nestedPorts = ArrivalGitRestorePorts(git: ports.git,
        read: { file, offset, maximum in
          try await check()
          guard node.capture.files.contains(file) else { throw Failure.invalidMember }
          // Each file's existing read port below is bound to this child's signed manifest.
          return try await childRead(node, file, offset, maximum)
        }, project: { path in
          try await project(path, request: request, fallback: ports.existingProject ?? ports.project)
        }, cloneObjects: ports.cloneObjects,
        normalizedTime: ports.normalizedTime, localVersion: ports.localVersion,
        retainConflict: ports.retainConflict, offer: ports.offer, checkpoint: ports.checkpoint,
        verifiedSubmodule: nested,
        publicationLocation: { try publishLocation($0, request: request) },
        relocateSavedLocation: { try resumeLocation($0, request: request) },
        existingProject: ports.existingProject ?? ports.project, requireExactDestination: true, deferOffer: true,
        primaryWorktreeId: primary.worktreeId, exactPaths: Set(plan.links.filter { $0.recordId == node.entry.recordId }.map { $0.child.path }),
        ancestorLocations: request.locations,
        verifiedSubmoduleReadback: { nested in try await childReadback(nested, parent: node.entry.recordId, plan: plan, ports: ports) },
        incomingVersion: ports.incomingVersion)
      let result = try await CloudArrivalGitRestore.restore(node.capture, account: plan.subject,
        deviceId: node.entry.originDeviceId, deviceName: name, journal: journal, ports: nestedPorts)
      let requested = try publishLocation(request.destination, request: request)
      guard result.destinations.contains(requested) else { throw Failure.wrongChild }
      return .init(snapshotId: result.snapshotId, destinations: [requested] + result.destinations.filter { $0 != requested },
        conflicts: result.conflicts, inertLinks: result.inertLinks, usedSibling: result.usedSibling, retainedFiles: result.retainedFiles,
        workingConflicts: result.workingConflicts, fileReceipts: result.fileReceipts, excludedSubmodules: result.excludedSubmodules)
  }

  static func childReadback(_ request: ArrivalGitRestoreNestedRequest, parent: String, plan: Plan,
    ports: ArrivalGitRestorePorts) async throws -> ArrivalGitRestoreChildReadback {
    let node = try plan.child(request.child, parent: parent)
    let primary = try plan.primary(node)
    let ordered = [primary] + node.capture.facts.worktrees.filter { $0.worktreeId != primary.worktreeId }
    guard let index = ordered.firstIndex(where: { $0.path == request.child.path && $0.head.oid == request.child.oid }) else { throw Failure.wrongChild }
    let main = try await project(primary.path, request: request, fallback: ports.existingProject ?? ports.project)
    if index == 0 { return .init(admin: main.appendingPathComponent(".git")) }
    let relative = ".git/worktrees/td-" + String(index)
    let target = try publishLocation(main, request: request).appendingPathComponent(relative)
    return .init(admin: main.appendingPathComponent(relative), gitFile: Data(("gitdir: " + target.path + "\n").utf8))
  }

  private static func project(_ path: PortablePath, request: ArrivalGitRestoreNestedRequest,
    fallback: @Sendable (PortablePath) async throws -> URL) async throws -> URL {
    if let location = request.locations.filter({ within(path, $0.path) }).max(by: { $0.path.segments.count < $1.path.segments.count }) {
      return path.segments.dropFirst(location.path.segments.count).reduce(location.current) { $0.appendingPathComponent($1) }
    }
    if within(path, request.parentPath) {
      return path.segments.dropFirst(request.parentPath.segments.count).reduce(request.currentParent) { $0.appendingPathComponent($1) }
    }
    return try await fallback(path)
  }

  private static func publishLocation(_ url: URL, request: ArrivalGitRestoreNestedRequest) throws -> URL {
    if let location = request.locations.filter({ contains(url, in: $0.current) }).max(by: { $0.current.pathComponents.count < $1.current.pathComponents.count }) {
      return try remap(url, from: location.current, to: location.published)
    }
    return try remap(url, from: request.currentParent, to: request.publishedParent)
  }

  private static func resumeLocation(_ url: URL, request: ArrivalGitRestoreNestedRequest) throws -> URL {
    if let location = request.locations.filter({ contains(url, in: $0.published) }).max(by: { $0.published.pathComponents.count < $1.published.pathComponents.count }) {
      return try remap(url, from: location.published, to: location.current)
    }
    let current = try remap(url, from: request.publishedParent, to: request.currentParent)
    return try remap(current, from: request.originalParent, to: request.currentParent)
  }

  private static func contains(_ url: URL, in root: URL) -> Bool {
    url == root || url.path.hasPrefix(root.path + "/")
  }

  private struct Request: Sendable {
    let entry: ArrivalEntry
    let plan: Plan
    let destination: URL
    let publishedDestination: URL
    let authority: BackendArrivalW2Code.Authority
    let ranges: BackendArrivalOriginalContent
    let perform: @Sendable () async throws -> ArrivalGitRestoreResult
    @TaskLocal static var current: Request?
    func require(entry: ArrivalEntry, index: ArrivalVerifiedIndex, destination: URL,
      authority: BackendArrivalW2Code.Authority) throws {
      try Task.checkCancellation()
      try authority.check()
      guard self.authority.account === authority.account, self.authority.attachment === authority.attachment,
        self.entry == entry, self.destination == destination else { throw Failure.changed }
      try plan.require(index: index, entry: entry)
      guard ArrivalGitRestoreAuthority.current != nil else { throw Failure.unreserved }
      try ArrivalGitRestoreAuthority.withMutation {}
    }
  }

  static func validateResult(_ result: ArrivalGitRestoreResult, entry: ArrivalEntry, plan: Plan, destination: URL,
    disposition: (PortablePath) throws -> ArrivalLocalDisposition) throws {
    guard result.snapshotId == entry.versionId, result.destinations.first == destination else { throw Failure.wrongChild }
    var pending = [entry.recordId], visited: Set<String> = []
    var files: [PortablePath: Int64] = [:]
    var modules: Set<PortablePath> = []
    while let id = pending.popLast() {
      guard visited.insert(id).inserted, let node = plan.nodes[id] else { continue }
      for file in node.capture.facts.worktrees.flatMap(\.files) {
        guard files[file.path] == nil else { throw Failure.wrongChild }
        files[file.path] = file.bytes
      }
      modules.formUnion(node.capture.facts.submodules.map(\.path))
      pending += plan.links.filter { $0.parent == id && plan.nodes[$0.recordId] != nil }.map(\.recordId)
    }
    guard result.fileReceipts.count == files.count, Set(result.fileReceipts.map(\.path)) == Set(files.keys),
      Set(result.excludedSubmodules).isSubset(of: modules) else { throw Failure.wrongChild }
    for receipt in result.fileReceipts {
      guard let bytes = files[receipt.path], try disposition(receipt.path) == receipt.disposition,
        receipt.arrivedBytes == (receipt.disposition == .required ? bytes : 0),
        receipt.excludedBytes == (receipt.disposition == .required ? 0 : bytes) else { throw Failure.wrongChild }
    }
    for path in result.excludedSubmodules where try disposition(path) == .required { throw Failure.wrongChild }
  }

  static func verifyMembers(_ file: ArrivalGitCaptureFile, entry: ArrivalEntry,
    members: [ArrivalIndexMember], subject: String, parts: any ArrivalReceivePartPort,
    check: @escaping @Sendable () async throws -> Void) async throws {
    var length: Int64 = 0
    for slice in file.slices {
      try await check()
      guard slice.length.value > 0, length <= file.bytes.value - slice.length.value,
        members.contains(where: { $0.bundleId == slice.bundleId }) else { throw Failure.invalidMember }
      let answer = try await parts.descriptor(bundleId: slice.bundleId)
      try await check()
      try answer.validate()
      let descriptor = answer.descriptor
      guard members.contains(.init(bundleId: slice.bundleId, descriptorHash: answer.descriptorHash)),
        descriptor.bundleId == slice.bundleId, descriptor.kind == "code", descriptor.projectId == entry.projectId,
        descriptor.storageClass == .secrets, descriptor.keyEpoch > 0, descriptor.keyEpoch <= entry.keyEpoch,
        slice.partNumber == 1 else { throw Failure.invalidMember }
      try CloudArrivalBundle.verifyDescriptor(descriptor, subject: subject, authorKey: answer.authorSignPublicJwk)
      length += slice.length.value
    }
    guard file.storageClass == .secrets, length == file.bytes.value else { throw Failure.invalidMember }
  }

  static func validate(_ original: ArrivalPinnedRangeStage.Original, entry: ArrivalEntry) throws {
    guard original.sourceId == entry.recordId, original.originalId == entry.versionId,
      original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
      original.storageClass == entry.storageClass, original.keyEpoch == entry.keyEpoch else { throw Failure.changed }
  }

  static func sameIndex(_ lhs: ArrivalVerifiedIndex, _ rhs: ArrivalVerifiedIndex) -> Bool {
    lhs.generation == rhs.generation && lhs.projectId == rhs.projectId && lhs.scanComplete && rhs.scanComplete
      && lhs.inventory == rhs.inventory && lhs.members == rhs.members && lhs.entries == rhs.entries
      && lhs.publication == rhs.publication
  }

  private static func requiredPath(_ entry: ArrivalEntry) throws -> PortablePath {
    guard let path = entry.path else { throw Failure.wrongChild }
    try path.validate()
    guard path.anchor == .project else { throw Failure.wrongChild }
    return path
  }
  private static func requiredProject(_ entry: ArrivalEntry) throws -> String {
    guard let project = entry.projectId else { throw Failure.wrongChild }
    return project
  }
  static func within(_ path: PortablePath, _ root: PortablePath) -> Bool {
    path.anchor == root.anchor && path.projectId == root.projectId && path.rootId == root.rootId && path.segments.starts(with: root.segments)
  }
  private static func relative(_ path: PortablePath, in root: PortablePath) -> String? {
    guard within(path, root), path.segments.count > root.segments.count else { return nil }
    return path.segments.dropFirst(root.segments.count).joined(separator: "/")
  }
  static func relativeSuffix(_ url: URL, in root: URL) throws -> [String] {
    guard url.isFileURL, root.isFileURL, url.path == url.standardizedFileURL.path,
      root.path == root.standardizedFileURL.path, url.path.hasPrefix(root.path + "/") else { throw ArrivalGitRestoreFailure.unsafePath }
    let components = Array(url.pathComponents.dropFirst(root.pathComponents.count))
    guard !components.isEmpty, components.allSatisfy(PortablePath.validSegment) else { throw ArrivalGitRestoreFailure.unsafePath }
    return components
  }
  static func remap(_ url: URL, from root: URL, to target: URL) throws -> URL {
    guard url.isFileURL, root.isFileURL, target.isFileURL else { throw ArrivalGitRestoreFailure.unsafePath }
    if url == root { return target }
    guard url.path.hasPrefix(root.path + "/") else { return url }
    return try relativeSuffix(url, in: root).reduce(target) { $0.appendingPathComponent($1) }
  }
  private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}
