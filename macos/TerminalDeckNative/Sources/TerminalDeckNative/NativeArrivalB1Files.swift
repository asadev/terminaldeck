import Darwin
import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Resolver installation is inert. All access below is through the enabled account's retained
/// owners; an owner not activated yet remains unavailable until the common sources-ready replay.
@MainActor
enum NativeArrivalB1Files {
  struct AccountOwners: Sendable {
    let boot: BackendCloudBootFiles?
    let cloudFolder: BackendCloudFolder?
    let artifacts: BackendCloudArtifacts?
    let records: BackendCloudLeanRecords?
    let kinds: BackendCloudKinds?
    let projectFolders: BackendCloudFolder?
    let generation: CloudArrivalWriteLifetime
  }
  enum Missing: Error, Equatable, Sendable {
    case retainedOwners, completeProfiles, pathOwner, rootOwner, commonInventory, protectedRevision
    case scopedManualVersion, ownerDeleteTransaction, independentProjectedReadback, hostedFileAuthority, scopedRetry, mappingCommitAuthority, completeRuleOwnership
  }

  static func accountOwners(_ context: NativeArrivalWaveContext) async throws -> AccountOwners {
    try await admitted(context)
    guard let running = NativeCloudBrainRegistration.current else { throw Missing.retainedOwners }
    return try await running.arrivalBindingOwners(subjectHash: subjectHash(context), lifetime: context.shared.lifetime)
  }
  static func fileAuthority(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalB1FileAuthority {
    try await admitted(context)
    guard let graph = context.owners?.production.files else { throw Missing.retainedOwners }
    return graph.arrivalFileAuthority
  }
  private static func admitted(_ context: NativeArrivalWaveContext) async throws {
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      context.owners != nil else { throw ArrivalFailure.unavailable }
    try await context.shared.check()
  }
  nonisolated static func currentChoices(_ dataRoot: URL) throws -> CloudSyncChoices {
    let bytes: Data
    do { bytes = try Data(contentsOf: NativeCloudSyncChoices.file(dataRoot: dataRoot)) }
    catch let error as NSError where error.domain == NSCocoaErrorDomain && [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) { return .init() }
    let value = try NativeRPCValue.parseJSON(bytes)
    guard let version = value["version"].number, Int(exactly: version) != nil,
      let off = value["off"].elements, off.allSatisfy({ $0.string != nil }) else { throw ArrivalFailure.unavailable }
    return .init(off: Set(off.compactMap { $0.string.flatMap(CloudSyncKind.init(rawValue:)) }))
  }

  private static func subjectHash(_ context: NativeArrivalWaveContext) -> String {
    NativeCloudAccountHash.hash(context.configuration.issuer + "\n" + context.shared.subject)
  }

  static func paths(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalPaths {
    try await admitted(context)
    guard let registry = context.recordOwners?.registry, let owners = context.owners else { throw Missing.retainedOwners }
    let revision = try registry.arrivalB1RootRevision()
    let snapshot = try await registry.arrivalW1RegisteredRoots(lifetime: context.shared.lifetime)
    // A path type is not an activated path owner. Never construct one here or turn its absence
    // into an exhaustive empty historical map.
    let pathOwner = try BackendCloudBrainPaths.arrivalRetained(
      subject: .init(issuer: context.configuration.issuer, sub: context.shared.subject), deviceId: context.shared.device.deviceId)
    let legacy = try await pathOwner.legacyAnchors()
    let pathRevision = try pathOwner.arrivalMappingRevision()
    let configuration = owners.production.configuration
    guard let folderOwner = BackendProjectFolders.installed else { throw Missing.rootOwner }
    let deck = folderOwner.terminalDeckFolder
    let loginPath = try await owners.root.providers.loginPath()
    try await context.shared.check()
    guard try registry.arrivalB1RootRevision() == revision else { throw CloudFailure.versionChanged }
    let roots = snapshot.roots.filter { $0.projectID != PROJProjects.independentID }
    var anchors = try [BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .home), localPath: configuration.homeDirectory.path),
      BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .deck), localPath: deck)]
    for root in roots {
      let identity = try PortablePath(anchor: .project, projectId: root.projectID, rootId: root.rootID)
      let aliases = legacy.filter { $0.identity == identity }.flatMap { [$0.localPath] + $0.legacyAliases }
      anchors.append(try .init(identity: identity, localPath: root.path, legacyAliases: Array(Set(aliases)).sorted()))
    }
    let registered = anchors.filter { $0.identity.anchor == .project }
    return try .init(anchors: anchors, tool: { reference in
      guard let binary = BackendNativeProviders.lookup(reference.toolId, path: loginPath) else { throw ArrivalPathFailure.missingTool }
      return binary
    }, catalogueExternal: { absolute in
      // Known registered roots only. No personal-folder discovery, path-derived id, session
      // promotion or age cutoff is admitted by this external catalog.
      let matches = registered.filter { absolute == $0.localPath || absolute.hasPrefix($0.localPath + "/") }
      guard let anchor = matches.max(by: { $0.localPath.count < $1.localPath.count }) else { throw ArrivalPathFailure.unknownRoot }
      return anchor
    }, validateCurrent: {
      guard try registry.arrivalB1RootRevision() == revision, folderOwner.terminalDeckFolder == deck,
        try pathOwner.arrivalMappingRevision() == pathRevision else { throw CloudFailure.versionChanged }
    })
  }

  nonisolated static func requireHostedFileAuthority(_ answer: NativeRPCValue) throws {
    guard answer["arrivalFileWriterLocks"].bool == true else { throw Missing.hostedFileAuthority }
  }

  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalW1Projects.Ports {
    try await admitted(context)
    guard let production = context.owners?.production, let graph = production.files,
      let registry = context.recordOwners?.registry, let sessions = production.sessions else { throw Missing.retainedOwners }
    var hosted: [(BackendHOSTClient, UUID)] = []
    #if TD_HOST_ACCOUNT_BRIDGE && TD_HOST_INTEGRATED
    guard let managed = production.hostManaged, let core = managed.coreClient, let agents = managed.managedClient else { throw Missing.hostedFileAuthority }
    // Only the agents keeper is given these services. The core keeper is asked only while it still holds a running
    // session (it leaves by itself when it holds none): without one there is no writer in it to lock.
    let coreHolds = core.isConnected && core.cachedSessions().contains { $0.exitCode == nil }
    for client in coreHolds ? [core, agents] : [agents] {
      let instance = client.hello.instance
      let answer = try await client.resource("mcp.projection", arguments: .object([]))
      try requireHostedFileAuthority(answer)
      guard client.isConnected, client.hello.instance == instance else { throw Missing.hostedFileAuthority }
      hosted.append((client, instance))
    }
    #elseif TD_HOST_INTEGRATED
    // The older core-only frontend exposes no retained resource/lease capability here.
    throw Missing.hostedFileAuthority
    #endif
    let account = try await accountOwners(context)
    guard let boot = account.boot, let folder = account.cloudFolder, let artifacts = account.artifacts,
      let projects = account.projectFolders else { throw Missing.rootOwner }
    let pathMap = try await paths(context)
    let projectClassifier = try await NativeArrivalB2Code.projectOwnership(context)
    let chatClassifier = try await NativeArrivalB6Chats.projectOwnership(context)
    let protect = try await NativeArrivalB3Secrets.projectProtection(context)
    let bootCustody = try await boot.arrivalFileCustody()
    let folderCustody = try await folder.arrivalFileCustody()
    let artifactCustody = try await artifacts.owner.arrivalFileCustody()
    let projectCustody = try await projects.arrivalFileCustody()
    let state = Live(context: context, registry: registry, paths: pathMap, owners: account,
      graph: graph, sessions: sessions.manager, hosted: hosted, projectCustody: projectCustody, bootCustody: bootCustody,
      folderCustody: folderCustody, artifactCustody: artifactCustody)
    let aiAuthority = BackendArrivalW4AI.Authority(subject: context.shared.subject,
      deviceId: context.shared.device.deviceId, lifetime: context.shared.lifetime, check: { try await context.shared.check() })
    var delivered = false
    defer {
      if !delivered {
        aiAuthority.stop()
        state.attachment.invalidate()
        state.manualAttachment.invalidate()
      }
    }
    let secrets = try await NativeArrivalB3Secrets.access(context)
    let ai = try await NativeArrivalSharedAIOwners.make(context, authority: aiAuthority, secrets: secrets)
    let declaredAI = try await ai.additionalSettings()
    guard declaredAI.complete, Set(declaredAI.sources.map(\.id)).count == declaredAI.sources.count,
      Set(declaredAI.sources.map(\.file)).count == declaredAI.sources.count else { throw Missing.completeRuleOwnership }
    // The AI/settings owner keeps these originals, fields and assets. W1 delegates exact
    // declared files, never sweeps an arbitrary profile home or duplicates its secret custody.
    let aiFiles = Set(declaredAI.sources.map(\.file))
    let rootRevision = try registry.arrivalB1RootRevision()
    var additional: [BackendArrivalProjects.Root] = []
    additional.append(try .init(sourceId: "cloud-folder", local: folder.folder, path: pathMap.export(folder.folder.path), kind: "cloud-folder"))
    additional.append(try .init(sourceId: "artifacts", local: artifacts.store, path: pathMap.export(artifacts.store.path), kind: "artifacts"))
    let extra = additional
    // G03's SharedOwners currently exposes additional file sources, not an immutable full
    // default/inactive-profile root proof. Do not label that missing home-rule coverage zero.
    let coverage: Set<BackendArrivalW1Projects.Partition> = Set(BackendArrivalW1Projects.kinds.filter { $0 != "rules" }
      .map { .init(projectId: nil, kind: $0) })
    let inventory = try await NativeArrivalW1ProjectsOwners.inventory(registry: registry, additionalRoots: extra,
      coverage: coverage, lifetime: context.shared.lifetime)
    guard try registry.arrivalB1RootRevision() == rootRevision else { throw CloudFailure.versionChanged }
    try state.install(inventory, revision: rootRevision)
    let targets: [(String, Set<String>)] = [("boot", ["rules"]), ("folder", ["cloud-folder"]), ("artifacts", ["artifacts"]), ("projects", ["project-folders"])]
    do {
      for (name, kinds) in targets {
        let access = state.access(kinds)
        switch name {
        case "boot": try await boot.arrivalBindFiles(access)
        case "folder": try await folder.arrivalBindFiles(access)
        case "artifacts": try await artifacts.owner.arrivalBindFiles(access)
        default: try await projects.arrivalBindFiles(access)
        }
      }
      try await context.shared.check()
    } catch {
      aiAuthority.stop()
      await graph.arrivalFileAuthority.releaseArrivalOwners(lifetime: state.attachment)
      graph.arrivalBindings.remove(state.cutId)
      await boot.arrivalUnbindFiles(state.cutId); await folder.arrivalUnbindFiles(state.cutId)
      await artifacts.owner.arrivalUnbindFiles(state.cutId); await projects.arrivalUnbindFiles(state.cutId)
      throw error
    }
    let authority = graph.arrivalFileAuthority
    let scan = BackendArrivalProjects.Ports(ownership: { path, node in
      try state.checkMapping()
      if aiFiles.contains(path) { return .otherRoot }
      if try projectClassifier(path, node) { return .code }
      if try chatClassifier(path, node) { return .chat }
      if BackendArrivalProjects.knownSecret(path.segments) { return .delegatedKey }
      if node.type == .socket { return .madeHere("runtime") }
      return .content
    }, protect: { candidate in
      try state.note(candidate)
      let protected = try protect(candidate)
      // W3's encrypted/raw keeper, rather than this ordinary keeper, must retain secret originals.
      guard protected.storageClass == .brain, protected.secrets.isEmpty else { throw Missing.protectedRevision }
      return protected
    }, version: { record, fingerprint, stamp in
      let candidate = try state.candidate(record)
      return try state.custody(candidate.kind).version(record: record, fingerprint: fingerprint, stamp: stamp,
        place: state.place(candidate))
    }, portableLink: { url, relative in
      let target = relative.hasPrefix("/") ? URL(fileURLWithPath: relative) : url.deletingLastPathComponent().appendingPathComponent(relative)
      return try pathMap.export(target.standardizedFileURL.path)
    }, disposition: { candidate in
      try state.note(candidate)
      return try state.disposition(kind: candidate.kind, place: state.place(candidate))
    })
    let projection = BackendArrivalW1Projects.Projection(resolve: { try state.mapping() }, document: { entry, bytes in
      guard entry.normalizedSha256 != nil else { return .raw }
      let fields = try CloudWire.decode([PathField].self, from: CloudWire.canonical(CloudValue(entry.payload.raw["pathFields"])))
      switch entry.payload.raw["format"].string {
      case "json": return .json(try JSONDecoder().decode(CloudValue.self, from: bytes), fields)
      default: throw Missing.independentProjectedReadback
      }
    })
    let owner = BackendArrivalW1Projects.Owner(lease: { entry, destination, operation in
      try authority.withPlacement(entry: entry, destination: destination, lifetime: context.shared.lifetime, operation: operation)
    }, retain: { entry, destination in try state.custody(entry.kind).retain(entry: entry, destination: destination) },
      verify: { entry, destination in try state.verify(entry, destination: destination) })
    delivered = true
    return .init(inventory: {
      try await context.shared.check()
      // A stale cut is refused. E8 re-enters the resolver after source/mapping activation;
      // a saved nil mapping or failed root never becomes a successful empty inventory.
      try state.checkMapping()
      return try state.inventory()
    }, scan: scan, captureLease: { try authority.withCapture(sourceId: $0, operation: $1) }, projection: projection, owner: owner,
      disposition: { entry in
        try await context.shared.check()
        return try state.disposition(entry)
      }, captured: { inventory, results in
        try state.checkMapping()
        guard results.allSatisfy(\.complete) else { throw ArrivalReceiveFailure.incompleteScan }
        // The immutable delegated facts are exposed, but the reserved common all-kind coverage
        // owner has no intake at this pin. Do not acknowledge an unrecorded delegated closure.
        if results.contains(where: { !$0.delegated.isEmpty || $0.files.contains(where: { $0.entry.kind == "keys" }) }) { throw Missing.commonInventory }
        try state.captured(results)
      }, catalog: { index, result in
        try await context.shared.check()
        guard index.isForAccount(context.shared.subject), index.scanComplete else { throw ArrivalReceiveFailure.invalidIndex }
        try await state.catalog(index, result: result)
        try await state.acknowledgePublications()
      }, observe: { changed in
        let first = await folder.arrivalObserve { changed("cloud-folder") }
        let second = await artifacts.owner.arrivalObserve { changed("artifacts") }
        let third = await projects.arrivalObserve { changed("project-folders"); changed("rules") }
        let fourth = await boot.arrivalObserve { changed("rules") }
        return {
          await folder.arrivalUnobserve(first); await artifacts.owner.arrivalUnobserve(second)
          await projects.arrivalUnobserve(third); await boot.arrivalUnobserve(fourth)
        }
      }, event: { _ in
        try state.checkMapping()
        try await state.acknowledgePublications()
      }, beforeLocalSession: {
        _ = try BackendArrivalB5LaunchScope.current()
        try await NativeArrivalB5AI.requiredFiles(context)
      }, sourceFailure: { reason in
        CloudSyncDiagnostics.shared.info("arrival files: " + reason)
      }, manual: .init(owners: {
        try await context.shared.check()
        return ["boot": boot, folder.profile.keeperKind: folder, artifacts.owner.profile.keeperKind: artifacts.owner,
          projects.profile.keeperKind: projects]
      }, contents: {
        let projectRows = try await registry.cloudLeanProjects()
        let projectNames = Dictionary(projectRows.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let names = await MainActor.run {
          Dictionary(NativeCloudAccount.shared.snapshot.devices.compactMap { device -> (String, String)? in
            guard let name = BackendCloudContentsWords.plain(device.shownName) else { return nil }
            return (device.deviceId, name)
          }, uniquingKeysWith: { first, _ in first })
        }
        return try state.manualRows(names: names, projects: projectNames)
      }, open: { id, version in try state.open(id, version: version) },
        useVersion: { id, version in try await state.useVersion(id, version: version) }),
      tools: { try state.tools(access: $0) }, action: { action, rpc in
        guard case .retry(let kind, let project) = action, let kind, BackendArrivalW1Projects.kinds.contains(kind) else { return false }
        guard rpc == nil, project == nil else { throw Missing.scopedRetry }
        try await context.shared.check(); try state.checkMapping()
        await context.shared.engine.sourceChanged(kind)
        return true
      }, onStop: {
        aiAuthority.stop()
        state.attachment.invalidate()
        state.manualAttachment.invalidate()
        await graph.arrivalFileAuthority.releaseArrivalOwners(lifetime: state.attachment)
        graph.arrivalBindings.remove(state.cutId)
        await boot.arrivalUnbindFiles(state.cutId); await folder.arrivalUnbindFiles(state.cutId)
        await artifacts.owner.arrivalUnbindFiles(state.cutId); await projects.arrivalUnbindFiles(state.cutId)
      }, attachment: state.attachment)
  }
}

extension NativeArrivalB1Files {
  /// This contains projection/capture handles only. Durable state remains in the supplied owners.
  private final class Live: @unchecked Sendable {
    let cutId = UUID()
    let attachment = CloudArrivalWriteLifetime()
    let manualAttachment = CloudArrivalWriteLifetime()
    let context: NativeArrivalWaveContext
    let registry: BackendPROJRegistry
    let paths: BackendArrivalPaths
    let owners: AccountOwners
    let graph: BackendCompositionFiles
    let sessions: BackendPTYManager
    let hosted: [(BackendHOSTClient, UUID)]
    let projectCustody: BackendArrivalB1FileAuthority.Custody
    let bootCustody: BackendArrivalB1FileAuthority.Custody
    let folderCustody: BackendArrivalB1FileAuthority.Custody
    let artifactCustody: BackendArrivalB1FileAuthority.Custody
    private let lock = NSLock()
    private var current: BackendArrivalW1Projects.Inventory?
    private var revision: String?
    private var candidates: [String: BackendArrivalProjects.Candidate] = [:]
    init(context: NativeArrivalWaveContext, registry: BackendPROJRegistry, paths: BackendArrivalPaths, owners: AccountOwners,
      graph: BackendCompositionFiles, sessions: BackendPTYManager, hosted: [(BackendHOSTClient, UUID)],
      projectCustody: BackendArrivalB1FileAuthority.Custody, bootCustody: BackendArrivalB1FileAuthority.Custody,
      folderCustody: BackendArrivalB1FileAuthority.Custody, artifactCustody: BackendArrivalB1FileAuthority.Custody) {
      self.context = context; self.registry = registry; self.paths = paths; self.owners = owners; self.graph = graph; self.sessions = sessions; self.hosted = hosted
      self.projectCustody = projectCustody; self.bootCustody = bootCustody; self.folderCustody = folderCustody; self.artifactCustody = artifactCustody
    }
    func access(_ kinds: Set<String>) -> BackendArrivalB1FileAuthority.OwnerAccess {
      let exclusion: BackendArrivalB1FileAuthority.Exclusion?
      switch kinds.first {
      case "rules": exclusion = owners.boot?.arrivalExclusion
      case "project-folders": exclusion = owners.projectFolders?.arrivalExclusion
      case "cloud-folder": exclusion = owners.cloudFolder?.arrivalExclusion
      case "artifacts": exclusion = owners.artifacts?.owner.arrivalExclusion
      default: exclusion = nil
      }
      return .init(id: cutId, account: context.shared.lifetime, generation: owners.generation, attachment: attachment, kinds: kinds,
        check: { [self] in try checkMapping() }, target: { [self] entry in
          let projection = BackendArrivalW1Projects.Projection(resolve: { try self.mapping() }, document: { _, _ in .raw })
          return try projection.destination(entry: entry)
        }, choice: { [self] entry in try choice(entry.kind) }, exclusion: exclusion, requiresRootReservation: true)
    }
    func choice(_ kind: String) throws -> Bool {
      let value: CloudSyncKind
      switch kind {
      case "project-folders": value = .projects
      case "rules": value = .instructionFiles
      case "cloud-folder": value = .cloudFolder
      case "artifacts": value = .artifacts
      default: throw ArrivalFailure.unavailable
      }
      return try NativeArrivalB1Files.currentChoices(context.dataRoot).isOn(value)
    }
    func currentBinding() throws {
      try graph.arrivalBindings.requireCurrent(cutId)
      guard hosted.allSatisfy({ $0.0.isConnected && $0.0.hello.instance == $0.1 }) else { throw Missing.hostedFileAuthority }
    }
    func checkMapping() throws {
      try BackendArrivalB1FileAuthority.withMutation(account: context.shared.lifetime, attachment: owners.generation) {
        try attachment.check()
        try graph.arrivalBindings.requireCurrent(cutId)
        try paths.checkCurrent()
        guard let expected = lock.withLock({ revision }), try registry.arrivalB1RootRevision() == expected else { throw CloudFailure.versionChanged }
      }
    }
    func inventory() throws -> BackendArrivalW1Projects.Inventory {
      try checkMapping()
      return try lock.withLock { guard let current else { throw ArrivalFailure.unavailable }; return current }
    }
    func mapping() throws -> BackendArrivalW1Projects.Projection.Mapping { try .init(paths: paths, roots: inventory().roots) }
    func install(_ inventory: BackendArrivalW1Projects.Inventory, revision: String) throws {
      try BackendArrivalB1FileAuthority.withMutation(account: context.shared.lifetime, attachment: owners.generation) {
        lock.withLock { current = inventory; self.revision = revision }
        var sources: [String: BackendArrivalB1FileAuthority.Binding] = [:]
        for root in inventory.roots { sources[root.sourceId] = try binding(root, destination: root.local) }
        graph.arrivalBindings.install(.init(id: cutId, sources: sources,
          destination: { [self] entry, url in
            let root = try root(entry)
            let projection = BackendArrivalW1Projects.Projection(resolve: { try self.mapping() }, document: { _, _ in .raw })
            _ = try projection.destination(entry: entry)
            guard try destination(entry).path == url.path else { throw ArrivalReceiveFailure.unsafePath }
            return try binding(root, destination: url, entry: entry)
          }, repository: { [self] key, roots in
            guard !roots.isEmpty, roots.allSatisfy({ $0.projectId == key.projectId }) else { throw ArrivalFailure.unavailable }
            let registered = try self.inventory().roots
            let mapped = try roots.map { path -> URL in
              guard registered.contains(where: { $0.path.anchor == path.anchor && $0.path.projectId == path.projectId
                && $0.path.rootId == path.rootId && path.segments.starts(with: $0.path.segments) }),
                path.anchor == .project else { throw Missing.rootOwner }
              return URL(fileURLWithPath: try paths.project(path))
            }
            guard let projects = owners.projectFolders, let expected = self.lock.withLock({ self.revision }) else {
              throw Missing.rootOwner
            }
            return .init(roots: mapped, exclusion: projects.arrivalExclusion,
              additionalExclusions: owners.boot.map { [$0.arrivalExclusion] } ?? [],
              account: context.shared.lifetime, attachment: attachment, ownerId: cutId,
              registry: registry, projectIds: [key.projectId], expectedRootRevision: expected,
              additionalLifetimes: [owners.generation], preflight: { [self] in try currentBinding() },
              check: { [self] in try checkMapping(); try idle(mapped) })
          }))
      }
    }
    func root(_ entry: ArrivalEntry) throws -> BackendArrivalProjects.Root {
      guard let path = entry.path else { throw ArrivalFailure.invalidWire }
      let matches = try inventory().roots.filter { $0.path.anchor == path.anchor && $0.path.projectId == path.projectId
        && $0.path.rootId == path.rootId && path.segments.starts(with: $0.path.segments) }
      guard let root = matches.max(by: { $0.path.segments.count < $1.path.segments.count }) else { throw Missing.rootOwner }
      return root
    }
    func binding(_ root: BackendArrivalProjects.Root, destination: URL, entry: ArrivalEntry? = nil) throws -> BackendArrivalB1FileAuthority.Binding {
      let exclusion: BackendArrivalB1FileAuthority.Exclusion
      switch root.kind {
      case "rules": guard let boot = owners.boot else { throw Missing.rootOwner }; exclusion = boot.arrivalExclusion
      case "cloud-folder": guard let owner = owners.cloudFolder else { throw Missing.rootOwner }; exclusion = owner.arrivalExclusion
      case "artifacts": guard let owner = owners.artifacts else { throw Missing.rootOwner }; exclusion = owner.owner.arrivalExclusion
      case "project-folders": guard let owner = owners.projectFolders else { throw Missing.rootOwner }; exclusion = owner.arrivalExclusion
      default: throw Missing.rootOwner
      }
      let additional = root.kind == "project-folders" ? (owners.boot.map { [$0.arrivalExclusion] } ?? []) : []
      guard let expected = lock.withLock({ revision }) else { throw Missing.rootOwner }
      return .init(roots: [root.local], exclusion: exclusion, additionalExclusions: additional,
        account: context.shared.lifetime, attachment: attachment, ownerId: cutId,
        resolveDestination: { [self] entry in
          guard entry.storageClass == .brain, entry.removed == nil,
            entry.kind == root.kind || (root.kind == "project-folders" && entry.kind == "rules"),
            try self.root(entry).sourceId == root.sourceId else { throw ArrivalReceiveFailure.unsupportedPlacement }
          let projection = BackendArrivalW1Projects.Projection(resolve: { try self.mapping() }, document: { _, _ in .raw })
          _ = try projection.destination(entry: entry)
          return try self.destination(entry)
        }, validateEntry: { [self] entry in
          if let entry {
            guard try dispositionUnlocked(entry) == .required else { throw ArrivalReceiveFailure.ownerBusy }
            try custody(entry.kind).requireArrivalOriginal(entry)
          }
        }, registry: registry, projectIds: root.path.projectId.map { [$0] } ?? [],
        expectedRootRevision: expected, additionalLifetimes: [owners.generation],
        preflight: { [self] in try currentBinding() }, check: { [self] in
          try checkMapping()
          try idle([destination])
        })
    }

    func idle(_ urls: [URL]) throws {
      guard hosted.allSatisfy({ $0.0.isConnected && $0.0.hello.instance == $0.1 }) else { throw Missing.hostedFileAuthority }
      for session in sessions.list() where session.exitCode == nil {
        let cwd = URL(fileURLWithPath: session.cwd).standardizedFileURL.resolvingSymlinksInPath().path
        if urls.contains(where: { url in
          let path = url.standardizedFileURL.resolvingSymlinksInPath().path
          return path == cwd || path.hasPrefix(cwd + "/") || cwd.hasPrefix(path + "/")
        }) { throw ArrivalReceiveFailure.ownerBusy }
      }
    }
    func profileHomeContains(_ path: PortablePath) throws -> Bool {
      try inventory().roots.contains { root in
        root.kind == "rules" && root.profileId != nil && root.path.anchor == path.anchor
          && root.path.projectId == path.projectId && root.path.rootId == path.rootId
          && path.segments.starts(with: root.path.segments)
      }
    }
    func custody(_ kind: String) throws -> BackendArrivalB1FileAuthority.Custody {
      switch kind {
      case "project-folders": return projectCustody
      case "rules": return bootCustody
      case "cloud-folder": return folderCustody
      case "artifacts": return artifactCustody
      default: throw Missing.protectedRevision
      }
    }
    func note(_ candidate: BackendArrivalProjects.Candidate) throws { try checkMapping(); lock.withLock { candidates[candidate.recordId] = candidate } }
    func candidate(_ id: String) throws -> BackendArrivalProjects.Candidate {
      try lock.withLock { guard let candidate = candidates[id] else { throw Missing.protectedRevision }; return candidate }
    }
    func place(_ candidate: BackendArrivalProjects.Candidate) -> String {
      if candidate.kind == "rules" {
        let source = BackendCloudBootFiles.sourceId(kind: candidate.path.anchor == .project ? .project : (CloudBootFilesPlaceKind(rawValue: candidate.root.provider) ?? .agents),
          identity: candidate.path.projectId ?? candidate.root.profileId ?? candidate.root.sourceId)
        return source + "\n" + candidate.path.segments.dropFirst(candidate.root.path.segments.count).joined(separator: "/")
      }
      if candidate.path.anchor == .project, let id = candidate.path.projectId {
        let key = CloudProjectFoldersRules.key(projectId: id)
        if owners.projectFolders?.roots.all[key]?.standardizedFileURL.path == candidate.root.local.standardizedFileURL.path {
          return key + "/" + candidate.path.segments.joined(separator: "/")
        }
        return "arrival/" + id + "/" + (candidate.path.rootId ?? "") + "/" + candidate.path.segments.joined(separator: "/")
      }
      return candidate.path.segments.dropFirst(candidate.root.path.segments.count).joined(separator: "/")
    }
    func disposition(kind: String, place: String) throws -> ArrivalLocalDisposition {
      let choice: CloudSyncKind
      switch kind {
      case "project-folders": choice = .projects
      case "rules": choice = .instructionFiles
      case "cloud-folder": choice = .cloudFolder
      case "artifacts": choice = .artifacts
      default: throw ArrivalFailure.unavailable
      }
      guard try NativeArrivalB1Files.currentChoices(context.dataRoot).isOn(choice) else { return .syncOff }
      return try custody(kind).disposition(place: place)
    }
    func destination(_ entry: ArrivalEntry) throws -> URL {
      guard let path = entry.path else { throw ArrivalFailure.invalidWire }
      if entry.payload.raw["type"].string == "symlink", let name = path.segments.last {
        let parent = try PortablePath(anchor: path.anchor, projectId: path.projectId, rootId: path.rootId, segments: Array(path.segments.dropLast()))
        return URL(fileURLWithPath: try paths.project(parent)).appendingPathComponent(name)
      }
      return URL(fileURLWithPath: try paths.project(path))
    }
    func disposition(_ entry: ArrivalEntry) throws -> ArrivalLocalDisposition {
      let root = try root(entry)
      var result: ArrivalLocalDisposition?
      try graph.arrivalFileAuthority.withCapture(sourceId: root.sourceId) { result = try dispositionUnlocked(entry) }
      guard let result else { throw ArrivalFailure.unavailable }
      return result
    }
    func dispositionUnlocked(_ entry: ArrivalEntry) throws -> ArrivalLocalDisposition {
      try checkMapping()
      let root = try root(entry)
      guard let path = entry.path else { throw ArrivalFailure.invalidWire }
      let local = try destination(entry)
      let candidate = BackendArrivalProjects.Candidate(root: root, path: path, local: local,
        node: .init(type: .other, identity: entry.recordId, bytes: entry.rawBytes.value, modifiedAt: entry.modifiedAt, mode: 0), kind: entry.kind)
      let choice = try disposition(kind: entry.kind, place: place(candidate))
      guard choice == .required else { return choice }
      return try custody(entry.kind).disposition(place: place(candidate), destination: local, registeredRoot: root.local)
    }
    func captured(_ results: [BackendArrivalProjects.Result]) throws {
      try checkMapping()
      for file in results.flatMap(\.files) where BackendArrivalW1Projects.kinds.contains(file.entry.kind) {
        let root = try root(file.entry)
        let fingerprint = CloudSyncBytes.hash(try CloudWire.canonical(file.entry.payload) + Data((file.entry.normalizedSha256 ?? file.entry.rawSha256).utf8))
        try graph.arrivalFileAuthority.withCapture(sourceId: root.sourceId) {
          try custody(file.entry.kind).remember(file.entry, fingerprint: fingerprint, published: false)
        }
      }
    }
    func catalog(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
      try checkMapping()
      // Exact original imported entries/parents/authors/stamps are kept even before a local
      // placement. Head adoption requires a matching independent placement receipt.
      for entry in index.entries where BackendArrivalW1Projects.kinds.contains(entry.kind) && entry.removed == nil {
        let owner = try custody(entry.kind)
        let fingerprint = CloudSyncBytes.hash(try CloudWire.canonical(entry.payload) + Data((entry.normalizedSha256 ?? entry.rawSha256).utf8))
        let root = try root(entry)
        let url = try destination(entry)
        if result == nil {
          let reservation = try await graph.arrivalFileAuthority.reserveArrivalOwner(sourceId: root.sourceId,
            entry: nil, lifetime: context.shared.lifetime)
          do {
            try reservation.withCommit {
              try owner.rememberCatalog(index, subject: context.shared.subject)
              try owner.remember(entry, fingerprint: fingerprint, published: true)
            }
            await reservation.release()
          } catch { await reservation.release(); throw error }
        }
        if let result, result.receipts.contains(where: { $0.recordId == entry.recordId && $0.versionId == entry.versionId && $0.rawSha256 == entry.rawSha256 }) {
          let reservation = try await graph.arrivalFileAuthority.reserveArrivalOwner(sourceId: root.sourceId,
            entry: entry, lifetime: context.shared.lifetime)
          do {
            try reservation.withCommit {
            guard try dispositionUnlocked(entry) == .required, try verify(entry, destination: url) else { throw ArrivalReceiveFailure.ownerVerification }
            guard let path = entry.path else { throw ArrivalFailure.invalidWire }
            let candidate = BackendArrivalProjects.Candidate(root: root, path: path, local: url,
              node: try BackendArrivalProjects.Disk.local.node(url), kind: entry.kind)
            try owner.adopt(entry, fingerprint: fingerprint, place: place(candidate))
            }
            await reservation.release()
          } catch { await reservation.release(); throw error }
        }
      }
    }
    func verify(_ entry: ArrivalEntry, destination: URL) throws -> Bool {
      let disk = BackendArrivalProjects.Disk.local
      let before = try disk.node(destination)
      if entry.payload.raw["type"].string == "symlink" {
        guard let path = entry.path else { throw ArrivalFailure.invalidWire }
        let target = try CloudWire.decode(PortablePath.self, from: CloudWire.canonical(CloudValue(entry.payload.raw["linkTarget"])))
        guard case .ready(let expected) = try paths.relativeLink(from: path, to: target) else { return false }
        return try before.type == .symlink && (try FileManager.default.destinationOfSymbolicLink(atPath: destination.path)) == expected
          && before.modifiedAt == Int64(exactly: entry.payload.raw["mtime"].number ?? Double(entry.modifiedAt))
          && (try disk.node(destination)) == before
      }
      guard let normalized = entry.normalizedSha256 else { return try custody(entry.kind).verify(entry, destination: destination) }
      guard before.type == .file, entry.payload.raw["format"].string == "json" else { throw Missing.independentProjectedReadback }
      let fields = try CloudWire.decode([PathField].self, from: CloudWire.canonical(CloudValue(entry.payload.raw["pathFields"])))
      var bytes = Data()
      var offset: Int64 = 0
      while offset < before.bytes {
        let chunk = try BackendArrivalW1Projects.Files.readFile(destination, offset: offset,
          maximum: Int(min(Int64(CloudArrivalBundle.readBufferBytes), before.bytes - offset)))
        guard !chunk.isEmpty else { throw ArrivalReceiveFailure.ownerVerification }
        bytes.append(chunk)
        offset += Int64(chunk.count)
      }
      let value = try CloudWire.decode(CloudValue.self, from: bytes, maximumBytes: bytes.count)
      let actual = try paths.readback(value, declarations: fields)
      return try CloudSyncBytes.hash(CloudWire.canonical(actual)) == normalized && disk.node(destination) == before
        && (before.mode & 0o777) == (Int(entry.payload.raw["mode"].number ?? 384) & 0o777)
        && before.modifiedAt == Int64(exactly: entry.payload.raw["mtime"].number ?? Double(entry.modifiedAt))
    }
    func acknowledgePublications() async throws {
      try await context.shared.check()
      guard let runtime = await context.shared.engine.publicationRuntime else { throw ArrivalFailure.unavailable }
      let publisher = await runtime.publisher
      let roots = try inventory().roots
      for kind in BackendArrivalW1Projects.kinds.sorted() {
        guard let root = roots.first(where: { $0.kind == kind || (kind == "rules" && $0.kind == "project-folders") }) else { continue }
        let owner = try custody(kind)
        var pending: [BackendArrivalB1FileAuthority.Custody.PublicationAcknowledgement] = []
        try graph.arrivalFileAuthority.withCapture(sourceId: root.sourceId) {
          pending = try owner.pendingPublicationAcknowledgements()
        }
        for acknowledgement in pending {
          try await context.shared.check()
          if let accepted = try await publisher.acceptedPublication(requestId: acknowledgement.receipt.requestId) {
            guard accepted == acknowledgement.receipt else { throw CloudFailure.idReused }
          }
          // The publisher decides whether a lost acknowledgement was already drained. A nil
          // lookup never authorizes discarding the owner's exact receipt on its own.
          try await publisher.acknowledgePublication(requestId: acknowledgement.receipt.requestId, ownerId: acknowledgement.ownerId)
          try graph.arrivalFileAuthority.withCapture(sourceId: root.sourceId) {
            try owner.publicationAcknowledged(acknowledgement)
          }
        }
      }
    }

    func tools(access: BackendDeckToolsAppAccess) throws -> [BackendDeckToolsDefinition] {
      try BackendArrivalW1Projects.Tools.ids.sorted().map { id in
        let retry = id == "cloud.arrival.files.retry"
        let title = retry ? "Retry file arrival" : "File arrival"
        let spec = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"),
          description: retry ? "Retry file arrival within your access." : "Read current file arrival within your access.",
          inputSchema: .object([
            .init("type", .string("object")),
            .init("properties", .object([
              .init("project", .object([.init("type", .string("string")), .init("minLength", .number(1))])),
              .init("kind", .object([.init("type", .string("string")),
                .init("enum", .array(BackendArrivalW1Projects.kinds.sorted().map(NativeRPCValue.string)))]))
            ])), .init("additionalProperties", .bool(false))
          ]), tier: retry ? .act : .read)
        return BackendDeckToolsDefinition(spec: spec, title: title) { [self] call, arguments in
          guard !call.cancellation.isCancelled, call.allowedTiers.contains(spec.tier),
            call.allowedTools.contains(spec.id) || call.allowedTools.contains(spec.wireName) else { throw ArrivalFailure.unavailable }
          try BackendDeckCoreCatalogueSchema.check(tool: spec, arguments: arguments)
          _ = try await access.caller(call)
          let original = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: arguments)
          guard original.subject == context.shared.subject else { throw ArrivalFailure.identityMismatch }
          try await access.authorize(call, spec.id, arguments, spec.tier, title, retry)
          let current = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: arguments)
          try original.requireSame(current)
          guard !call.cancellation.isCancelled else { throw CancellationError() }
          let value: NativeRPCValue
          if retry {
            if let project = arguments["project"].string, original.projects != Set([project]) {
              // The serving owner must issue the narrowed capability from the requested
              // selection. Reconstructing Scope here would drop its final grant authority.
              throw Missing.scopedRetry
            }
            for kind in arguments["kind"].string.map({ [$0] }) ?? BackendArrivalW1Projects.kinds.sorted() {
              try await context.shared.engine.sourceChanged(kind, scope: original)
            }
            value = .object([.init("requested", .bool(true))])
          } else {
            let scoped = BackendArrivalW1Projects.Tools.Scope(account: original.subject, grantRevision: original.revision,
              projects: original.projects ?? [],
              accountWide: original.projects == nil && original.folders == nil && original.providers == nil,
              folders: original.folders, providers: original.providers)
            let rows = try original.withCurrentGrant {
              try self.rows(scope: scoped, kind: arguments["kind"].string).filter {
                arguments["project"].string == nil || $0.projectId == arguments["project"].string
              }
            }
            value = .object([.init("items", .array(rows.map {
              .object([.init("name", .string($0.name)), .init("kind", .string($0.kind)), .init("state", .string($0.state))])
            }))])
          }
          guard !call.cancellation.isCancelled else { throw CancellationError() }
          try original.requireSame(try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: arguments))
          try await access.record(call, spec.id, arguments, .object([.init("ok", .bool(true))]))
          return .value(value)
        }
      }
    }

    func rows(scope: BackendArrivalW1Projects.Tools.Scope, kind: String?) throws -> [BackendArrivalW1Projects.Tools.Row] {
      let inventory = try inventory()
      if kind == "rules", scope.accountWide, !inventory.coverage.contains(.init(projectId: nil, kind: "rules")) {
        throw Missing.completeRuleOwnership
      }
      return inventory.roots.filter { root in
        guard (kind == nil || root.kind == kind), (scope.accountWide || root.path.projectId.map(scope.projects.contains) == true) else { return false }
        if let folders = scope.folders {
          let path = root.local.standardizedFileURL.resolvingSymlinksInPath().path
          guard folders.contains(where: { allowed in
            let value = URL(fileURLWithPath: allowed).standardizedFileURL.resolvingSymlinksInPath().path
            return path == value || path.hasPrefix(value + "/")
          }) else { return false }
        }
        if root.provider != "project", let providers = scope.providers, !providers.contains(root.provider) { return false }
        return true
      }.map {
        .init(projectId: $0.path.projectId, kind: $0.kind, name: $0.local.lastPathComponent, state: "Not verified")
      }
    }
    func manualRows(names: [String: String], projects: [String: String]) throws -> [BackendCloudContents.Item] {
      try checkMapping()
      let sources = try inventory().roots
      var seen = Set<String>(), rows: [BackendCloudContents.Item] = []
      for root in sources where seen.insert(root.kind).inserted {
        try graph.arrivalFileAuthority.withCapture(sourceId: root.sourceId) {
          rows += try custody(root.kind).manualRows(names: names, projects: projects)
        }
      }
      return rows
    }
    func useVersion(_ id: String, version: String) async throws {
      try checkMapping()
      let lease = BackendArrivalW8Delete.Lease(account: context.shared.lifetime, attachment: manualAttachment)
      for kind in BackendArrivalW1Projects.kinds.sorted() {
        let owner = try custody(kind)
        let access = self.access([kind])
        guard let exclusion = access.exclusion else { throw Missing.rootOwner }
        var current: ArrivalEntry?
        try exclusion.withExclusive {
          try BackendArrivalB1FileAuthority.withMutation(account: context.shared.lifetime, attachment: owners.generation) {
            try attachment.check()
            current = try owner.manualEntry(id)
          }
        }
        guard let current else { continue }
        let root = try root(current)
        let reservation = try await graph.arrivalFileAuthority.reserveArrivalOwner(sourceId: root.sourceId,
          entry: current, lifetime: context.shared.lifetime)
        do {
          // The reservation already owns the actual ordinary gate. Re-entering the owning
          // actor's enter()/leave() here would wait for this same token and deadlock.
          let result = try owner.perform(.useVersion(id, version), lease: lease, access: access, reservation: reservation)
          guard case .done = result else { throw ArrivalFailure.unavailable }
          await reservation.release()
        } catch { await reservation.release(); throw error }
        await context.shared.engine.sourceChanged(kind)
        return
      }
      throw ArrivalFailure.unavailable
    }
    func open(_ id: String, version: String?) throws -> Data? {
      try checkMapping()
      for kind in BackendArrivalW1Projects.kinds.sorted() {
        let owner = try custody(kind)
        guard let entry = try owner.manualEntry(id), let path = entry.path else { continue }
        let root = try root(entry)
        let destination = URL(fileURLWithPath: try paths.project(path))
        var data: Data?
        try graph.arrivalFileAuthority.withCapture(sourceId: root.sourceId) {
          data = try owner.manualOpen(record: id, version: version, destination: destination)
        }
        return data
      }
      throw ArrivalFailure.unavailable
    }
  }
}
