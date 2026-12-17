import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// S3: resolved only behind the enabled, entitled, authenticated account gate. The classifier
/// reads the registry independently; it never calls the W2 factory (which consumes B1).
@MainActor
enum NativeArrivalB2Code {
  private typealias Missing = BackendArrivalB2CodeOwners.Unavailable

  static func projectOwnership(_ context: NativeArrivalWaveContext) async throws
    -> (@Sendable (PortablePath, BackendArrivalProjects.Node) throws -> Bool) {
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      context.owners != nil, let registry = context.recordOwners?.registry,
      let actions = await BackendCodeBackupHolder.shared.actions else { throw Missing.retainedCodeOwner }
    try await context.shared.check()
    let retained = await actions.arrivalB2RetainedOwners()
    // B1 calls this directly, so do not call B1.paths here: that would recurse into its classifier.
    let revision = try registry.arrivalB1RootRevision()
    let cut = try await registry.arrivalW1RegisteredRoots(lifetime: context.shared.lifetime)
    let projects = cut.projects.filter { $0.id != PROJProjects.independentID }
    let roots = cut.roots.filter { $0.projectID != PROJProjects.independentID }
    guard projects.allSatisfy({ project in
      !project.folders.isEmpty && Set(roots.filter { $0.projectID == project.id }.map(\.path)) == Set(project.folders)
    }) else { throw Missing.incompleteInventory }
    let anchors = try roots.map { root in
      try BackendArrivalPaths.Anchor(identity: PortablePath(anchor: .project, projectId: root.projectID, rootId: root.rootID), localPath: root.path)
    }
    // A complete empty registry still needs a throwing classifier for paths it cannot own.
    guard !anchors.isEmpty else {
      return { path, _ in
        try context.shared.lifetime.check()
        guard try registry.arrivalB1RootRevision() == revision else { throw CloudFailure.versionChanged }
        guard path.anchor == .project else { return false }
        throw ArrivalPathFailure.unknownRoot
      }
    }
    let paths = try BackendArrivalPaths(anchors: anchors)
    let discoveries = try await discover(roots: roots.map { URL(fileURLWithPath: $0.path) },
      paths: paths, retained: retained, context: context)
    let commonNodes = try await ArrivalRepositoryScanTask.run {
      try Dictionary(uniqueKeysWithValues: discoveries.map { ($0.commonGitDirectory.path, try BackendArrivalB2CodeOwners.directoryIdentity($0.commonGitDirectory)) })
    }
    let aliasRevision = try retained.ledger.arrivalAliasRevision()
    let pinned = BackendArrivalB2CodeOwners.OwnershipCut(roots: anchors.map(\.identity),
      repositories: try discoveries.flatMap(\.worktrees).map { try paths.export($0.path) },
      commonDirectories: try discoveries.map { try paths.export($0.commonGitDirectory.path) },
      revision: revision + ":" + aliasRevision, current: {
        try context.shared.lifetime.check()
        return try registry.arrivalB1RootRevision() + ":" + retained.ledger.arrivalAliasRevision()
      }, validate: { path, node in
        try BackendArrivalB2CodeOwners.validateOwnership(path, node: node, anchors: anchors,
          repositories: discoveries.flatMap(\.worktrees), commonNodes: commonNodes)
      })
    try await context.shared.check()
    guard try registry.arrivalB1RootRevision() == revision,
      try retained.ledger.arrivalAliasRevision() == aliasRevision else { throw CloudFailure.versionChanged }
    return { path, node in try pinned.owns(path, node: node) }
  }

  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalW2Code.Owners? {
    let shared = context.shared
    guard shared.capabilities.enabled, shared.capabilities.storageEntitled else { return nil }
    try await shared.check()
    guard let graph = context.owners, let fileGraph = graph.production.files,
      let registry = context.recordOwners?.registry, graph.production.authority != nil,
      let actions = await BackendCodeBackupHolder.shared.actions else { throw Missing.retainedCodeOwner }
    let retained = await actions.arrivalB2RetainedOwners()
    let fileAuthority = try await NativeArrivalB1Files.fileAuthority(context)
    let secrets = try await NativeArrivalB3Secrets.access(context)
    let scratch = shared.directory
    return .init(inventory: {
      try await inventory(context, registry: registry, retained: retained)
    }, exportPath: { url in
      try await shared.check()
      let paths = try await NativeArrivalB1Files.paths(context)
      return try paths.export(url.path)
    }, projectPath: { path in
      try await shared.check()
      let paths = try await NativeArrivalB1Files.paths(context)
      return URL(fileURLWithPath: try paths.project(path))
    }, identity: { url in
      try await shared.check()
      return try await ArrivalRepositoryScanTask.run { try BackendArrivalB2CodeOwners.identity(url, ledger: retained.ledger) }
    }, credentialRef: { exact in
      try await shared.check()
      return try await secrets.credentialReference(exactURL: exact)
    }, remoteReachable: { name, url in
      try await BackendArrivalB2CodeOwners.probe(name: name, url: url, retained: retained,
        scratch: scratch, check: { try await shared.check() }) != nil
    }, incrementalBase: { facts in
      var evidence: [BackendArrivalB2CodeOwners.RemoteEvidence] = []
      for remote in facts.remotes where remote.reachableAtCapture {
        if let proof = try await BackendArrivalB2CodeOwners.probe(name: remote.name, url: remote.url,
          retained: retained, scratch: scratch, check: { try await shared.check() }) { evidence.append(proof) }
      }
      return BackendArrivalB2CodeOwners.incrementalBase(facts, evidence: evidence)
    }, disposition: { _ in
      try await shared.check()
      if !NativeCloudSyncChoices.isOn(.codeBackup, dataRoot: context.dataRoot) { return .syncOff }
      // The released code owner has no repository/file mark routing API. A successful required
      // answer here would silently override hand deletions. B1's reservation alone cannot supply it.
      throw Missing.fileMarks
    }, preserveFiles: { raw, known, authority in
      try authority.check()
      return try await CloudArrivalRepository.preservingFiles(raw, known: known) { _ in
        try authority.check()
        throw Missing.fileMarks
      }
    }, writer: { key, roots, authority, work in
      try await fileAuthority.withRepository(key: key, roots: roots, authority: authority, operation: work)
    }, cloneObjects: { _, _, _ in
      throw Missing.retainedCodeOwner
    }, submodule: { _, _ in throw Missing.verifiedSubmodule },
      normalizedTime: { _, _ in throw Missing.originClock },
      localVersion: { _ in throw Missing.originalVersions },
      retainConflict: { _ in throw Missing.conflictKeeper },
      offer: { _ in throw BackendArrivalB6Unavailable.siblingOfferOwner },
      authorName: { device in
        try await shared.check()
        return try await authorName(device, context: context)
      }, changes: {
        try await shared.check()
        let watches = fileGraph.watches
        let observation = RepositoryObservation(check: { try await shared.check() }, roots: {
          let current = try await inventory(context, registry: registry, retained: retained)
          guard current.complete else { throw Missing.incompleteInventory }
          return current.roots.map(\.directory)
        }, observe: { roots in
          try await observe(roots: roots, lifetime: shared.lifetime, check: { try await shared.check() },
            acquire: { roots, owner in try await watches.arrivalAcquire(roots: roots, ownerId: owner) },
            release: { await watches.arrivalRelease($0) },
            subscribe: { await watches.observeGit($0) }, unsubscribe: { await watches.removeObserver($0) })
        })
        let listener = "arrival-code-roots:" + UUID().uuidString
        return try await observation.start { changed in
          try await graph.root.registry.subscribe("project-registry:changed", ownerID: listener) { _ in
            try await changed()
          }
        }
      }, grantRevision: { call in
        let scope = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: .object([]))
        guard scope.subject == shared.subject else { throw BackendArrivalCodeFailure.unavailable }
        return try scope.withCurrentGrant { scope.revision }
      }, progress: { status in await NativeArrivalB10Bindings.codeProgress(context, status: status) },
      manual: .init(owners: { [:] }, contents: { throw Missing.retainedCodeOwner },
        open: { _, _ in throw Missing.retainedCodeOwner }, useVersion: { _, _ in throw Missing.retainedCodeOwner }),
      fileDisposition: { _ in throw Missing.fileMarks },
      rememberArrival: { facts, destinations in try retained.ledger.arrivalRememberRestore(facts, destinations: destinations) },
      callerScope: { call in
        try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: .object([]))
      })
  }

  /// G16 owns the real watch lease. This adapter owns just its observer/token and never
  /// calls removeOwner/stop, which would detach UI or another account's observations.
  nonisolated static func observe(roots: [URL], lifetime: CloudArrivalWriteLifetime,
    check: @escaping @Sendable () async throws -> Void,
    acquire: @Sendable ([URL], UUID) async throws -> UUID,
    release: @escaping @Sendable (UUID) async -> Void,
    subscribe: @Sendable (@escaping @Sendable (String, NativeRPCValue) async -> Void) async -> UUID,
    unsubscribe: @escaping @Sendable (UUID) async -> Void) async throws -> BackendArrivalW2Code.Observation {
    try await check()
    let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let observer = await subscribe { root, _ in
      guard roots.contains(where: { root == $0.path || root.hasPrefix($0.path + "/") }) else { return }
      do {
        try lifetime.check()
        stream.continuation.yield(())
      } catch { stream.continuation.finish() }
    }
    var token: UUID?
    do {
      try await check()
      token = try await acquire(roots, UUID())
      try await check()
      guard let token else { throw Missing.repositoryEvents }
      let drain = NativeArrivalB5AI.ObservationDrain(cancel: {
        await unsubscribe(observer)
        await release(token)
        stream.continuation.finish()
      }, stopped: {})
      return .init(events: stream.stream, cancel: { await drain.stop() })
    } catch {
      await unsubscribe(observer)
      if let token { await release(token) }
      stream.continuation.finish()
      throw error
    }
  }

  /// Registry edits renew leases over the current complete root cut. Old watches stay until
  /// the replacement is acquired, and a failed cut only wakes W2's failed-scan path. Neither
  /// a UI watch nor an unavailable/shorter inventory becomes the new account inventory.
  actor RepositoryObservation {
    private let check: @Sendable () async throws -> Void
    private let roots: @Sendable () async throws -> [URL]
    private let observe: @Sendable ([URL]) async throws -> BackendArrivalW2Code.Observation
    private let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    private var subscription: NativeRPCSubscription?
    private var currentRoots: Set<URL>?
    private var current: BackendArrivalW2Code.Observation?
    private var currentID = UUID()
    private var forwarding: Task<Void, Never>?
    private var refreshes: [UUID: Task<Void, Error>] = [:]
    private var refreshID = UUID()
    private var starting = false
    private var stopped = false
    private var draining: Task<Void, Never>?

    init(check: @escaping @Sendable () async throws -> Void,
      roots: @escaping @Sendable () async throws -> [URL],
      observe: @escaping @Sendable ([URL]) async throws -> BackendArrivalW2Code.Observation) {
      self.check = check
      self.roots = roots
      self.observe = observe
    }

    func start(subscribe: @Sendable (@escaping @Sendable () async throws -> Void) async throws -> NativeRPCSubscription)
      async throws -> BackendArrivalW2Code.Observation {
      guard !stopped, !starting, subscription == nil else { throw CancellationError() }
      starting = true
      defer { starting = false }
      let subscription = try await subscribe { [weak self] in
        guard let self else { throw CancellationError() }
        do { try await self.refresh() }
        catch {
          await self.failed()
          throw error
        }
      }
      guard !stopped else {
        await subscription.cancelAndWait()
        throw CancellationError()
      }
      self.subscription = subscription
      do {
        // W2 performs its initial scan explicitly; only later registry edits notify it.
        try await refresh(notify: false)
        return .init(events: stream.stream, cancel: { await self.stop() })
      } catch {
        await stop()
        throw error
      }
    }

    private func failed() { if !stopped { stream.continuation.yield(()) } }

    private func refresh(notify: Bool = true) async throws {
      guard !stopped else { throw CancellationError() }
      let id = UUID()
      let task = Task { try await self.update(notify: notify) }
      refreshes[id] = task
      defer { refreshes[id] = nil }
      try await withTaskCancellationHandler {
        try await task.value
      } onCancel: { task.cancel() }
    }

    private func update(notify: Bool) async throws {
      refreshID = UUID()
      let refreshID = refreshID
      try await check()
      let roots = try await roots()
      try await check()
      guard !stopped, self.refreshID == refreshID else { throw CancellationError() }
      if currentRoots == Set(roots) {
        if notify { stream.continuation.yield(()) }
        return
      }
      let next = try await observe(roots)
      do {
        try await check()
        guard !stopped, self.refreshID == refreshID else { throw CancellationError() }
      } catch {
        await next.cancel()
        throw error
      }
      let old = current
      let oldTask = forwarding
      let id = UUID()
      current = next
      currentID = id
      currentRoots = Set(roots)
      forwarding = Task { [weak self] in
        for await _ in next.events {
          guard !Task.isCancelled else { break }
          await self?.emit(id)
        }
      }
      oldTask?.cancel()
      await old?.cancel()
      await oldTask?.value
      if !stopped, notify { stream.continuation.yield(()) }
    }

    private func emit(_ id: UUID) {
      if !stopped, id == currentID { stream.continuation.yield(()) }
    }

    private func stop() async {
      if let draining {
        await draining.value
        return
      }
      stopped = true
      refreshID = UUID()
      let pending = Array(refreshes.values)
      let forwarding = forwarding
      let observation = current
      let subscription = subscription
      self.forwarding = nil
      current = nil
      self.subscription = nil
      for task in pending { task.cancel() }
      forwarding?.cancel()
      let task = Task {
        await subscription?.cancelAndWait()
        for task in pending { _ = await task.result }
        await observation?.cancel()
        await forwarding?.value
      }
      draining = task
      await task.value
      stream.continuation.finish()
    }
  }

  private static func authorName(_ device: String, context: NativeArrivalWaveContext) async throws -> String {
    try await context.shared.check()
    guard let row = NativeCloudAccount.shared.snapshot.devices.first(where: { $0.deviceId == device }),
      let name = BackendCloudContentsWords.plain(row.shownName), !name.isEmpty else { throw BackendArrivalCodeFailure.unavailable }
    return name
  }

  private static func inventory(_ context: NativeArrivalWaveContext, registry: BackendPROJRegistry,
    retained: BackendArrivalB2CodeOwners.Retained) async throws -> BackendArrivalW2Code.Inventory {
    try await context.shared.check()
    let revision = try registry.arrivalB1RootRevision()
    let snapshot = try await registry.arrivalW1RegisteredRoots(lifetime: context.shared.lifetime)
    let projects = snapshot.projects.filter { $0.id != PROJProjects.independentID }
    let roots = snapshot.roots.filter { $0.projectID != PROJProjects.independentID }
    guard projects.allSatisfy({ project in
      !project.folders.isEmpty && Set(roots.filter { $0.projectID == project.id }.map(\.path)) == Set(project.folders)
    }) else { throw Missing.incompleteInventory }
    let paths = try await NativeArrivalB1Files.paths(context)
    let discoveries = try await discover(roots: roots.map { URL(fileURLWithPath: $0.path) }, paths: paths,
      retained: retained, context: context)
    _ = discoveries
    try await context.shared.check()
    guard try registry.arrivalB1RootRevision() == revision else { throw CloudFailure.versionChanged }
    return .init(roots: try roots.map { root in
      guard let project = projects.first(where: { $0.id == root.projectID }) else { throw Missing.incompleteInventory }
      return .init(projectId: root.projectID, rootId: root.rootID, projectName: project.name, directory: URL(fileURLWithPath: root.path))
    }, complete: true)
  }

  private static func discover(roots: [URL], paths: BackendArrivalPaths,
    retained: BackendArrivalB2CodeOwners.Retained, context: NativeArrivalWaveContext) async throws -> [ArrivalRepositoryDiscovery] {
    let ports = ArrivalRepositoryPorts(git: ArrivalRepositoryNativeGit(scratch: context.shared.directory),
      files: ArrivalRepositoryNativeFiles(), exportPath: { try paths.export($0.path) },
      identity: { try BackendArrivalB2CodeOwners.identity($0, ledger: retained.ledger) },
      credentialRef: { _ in throw Missing.safeTransport })
    let discoveries = try await CloudArrivalRepository.discover(roots: roots, ports: ports)
    try await context.shared.check()
    try await ArrivalRepositoryScanTask.run {
      try BackendArrivalB2CodeOwners.admit(discoveries, paths: paths, ledger: retained.ledger, lifetime: context.shared.lifetime)
    }
    return discoveries
  }
}
