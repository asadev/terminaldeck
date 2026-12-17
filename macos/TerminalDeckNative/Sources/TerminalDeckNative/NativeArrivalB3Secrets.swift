import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

@MainActor
enum NativeArrivalB3Secrets {
  enum Unavailable: Error {
    case accountGraph, looseMarks, looseWriter, scopedRetry, declaredProjectFields, keeperManual
  }
  static func access(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalB3SecretAccess {
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      let live = context.secretOwners, let graph = NativeCloudSecrets.shared.graph else { throw Unavailable.accountGraph }
    try await context.shared.check()
    let subject = CloudSubject(issuer: context.configuration.issuer, sub: context.shared.subject)
    let access = try await graph.arrivalAccess(subject: subject, deviceId: context.shared.device.deviceId,
      custody: live.conflicts, lifetime: context.shared.lifetime, check: {
        try await context.shared.check()
        try await MainActor.run {
          guard NativeCloudSecrets.shared.graph === graph else { throw Unavailable.accountGraph }
        }
      }, root: { epoch in
        try await context.shared.check()
        return try await context.shared.engine.unlock.rootKey(storageClass: .secrets, keyEpoch: epoch)
      })
    // G73 returns the engine's account-owned instances, prepared before any wave factory.
    // Access never attaches another content adapter or constructs its own stage/cache directory.
    let content = try await context.shared.engine.arrivalContent()
    let stage = try await context.shared.engine.arrivalReceiveStage()
    try await access.bindContent(content, stage: stage)
    try await access.bindServerReferences { reference in
      try await context.shared.check()
      let owner = await MainActor.run { context.owners?.production.serversOwner }
      guard let owner else { return nil }
      let snapshot = try await owner.arrivalCredentialReferenceSnapshot()
      let matches = snapshot.filter { $0.reference == reference }
      guard matches.count <= 1 else { throw BackendArrivalB3SecretAccess.Failure.ambiguousReference }
      try await context.shared.check()
      return matches.first
    }
    try await context.shared.check()
    return access
  }
  static func projectProtection(_ context: NativeArrivalWaveContext) async throws
    -> (@Sendable (BackendArrivalProjects.Candidate) throws -> BackendArrivalProjects.Protected) {
    try await context.shared.check()
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled else { throw ArrivalFailure.featureDisabled }
    let paths = try await NativeArrivalB1Files.paths(context)
    let authority = try await NativeArrivalB1Files.fileAuthority(context)
    return { candidate in
      try context.shared.lifetime.check()
      var protected: BackendArrivalProjects.Protected?
      try authority.withCapture(sourceId: candidate.root.sourceId) {
        guard try paths.project(candidate.path) == candidate.local.path else { throw ArrivalFailure.identityMismatch }
        let parts = candidate.path.segments.map { $0.lowercased() }
        // These formats contain declared secret/path leaves. Their real configuration owner must
        // supply the projection; exporting them as an ordinary opaque file would leak credentials.
        let file = parts.last ?? ""
        let suffix = parts.suffix(2).joined(separator: "/")
        if file == ".mcp.json" || [".claude/settings.json", ".gemini/settings.json", ".codex/config.toml"].contains(suffix)
          || file.hasSuffix(".keychain-db") {
          throw Unavailable.declaredProjectFields
        }
        let classified = CloudSecretsPolicy.classify(relativePath: parts.joined(separator: "/"), sourceId: candidate.root.sourceId)
        guard !BackendArrivalKeys.excludedAuthentication(candidate.path) else { throw ArrivalFailure.unavailable }
        protected = .init(storageClass: classified.storageClass, content: .file(candidate.local))
      }
      guard let protected else { throw ArrivalFailure.unavailable }
      return protected
    }
  }
  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalW3Keys.Bindings? {
    try await context.shared.check()
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      context.owners != nil, context.secretOwners != nil else { return nil }
    let secrets = try await access(context)
    guard let graph = NativeCloudSecrets.shared.graph else { throw Unavailable.accountGraph }
    let paths = try await NativeArrivalB1Files.paths(context)
    let authority = try await NativeArrivalB1Files.fileAuthority(context)
    let retained = try await graph.arrivalOwners().2
    let graphFence = try await graph.arrivalMutationFence()
    let signing = try await NativeArrivalB4Signing.make(context, secrets: secrets)
    var logical: [BackendArrivalW3Keys.LogicalOwner] = []
    for store in retained where store.domain != .browserPassword {
      let file = try PortablePath(anchor: .deck, segments: ["keys", "logical", store.sourceId])
      if let saved = store as? BackendProjectSecretFilesSavedDeleteOwner {
        try await saved.arrivalConfigure(deviceId: context.shared.device.deviceId)
        logical.append(.init(owner: .init(saved: saved), capture: {
          try await context.shared.check()
          let epoch = try await graph.activateArrivalOwners()
          return try await saved.arrivalCapture(deviceId: context.shared.device.deviceId, epoch: epoch, file: file)
        }, disposition: { value in
          if !NativeCloudSyncChoices.isOn(.secrets, dataRoot: context.dataRoot) { return .syncOff }
          return try await saved.arrivalDisposition(value.record.recordId)
        }, withWriter: { try await saved.arrivalWithWriter($0) },
          mergeOriginal: { try await saved.arrivalMerge($0) }))
      } else if let project = store as? BackendProjectSecretFilesStore {
        try await project.arrivalConfigure(deviceId: context.shared.device.deviceId, fileAuthority: authority, paths: paths)
        logical.append(.init(owner: .init(projectSecrets: project), capture: {
          let epoch = try await graph.activateArrivalOwners()
          return try await project.arrivalCapture(deviceId: context.shared.device.deviceId, epoch: epoch, file: file)
        }, disposition: { value in
          if !NativeCloudSyncChoices.isOn(.secrets, dataRoot: context.dataRoot) { return .syncOff }
          return try await project.arrivalDisposition(value.record.recordId)
        }, withWriter: { try await project.arrivalWithWriter($0) },
          mergeOriginal: { try await project.arrivalMerge($0) }))
      } else { throw BackendArrivalW3Keys.Failure.ownerUnavailable }
    }
    let logicalOwners = logical
    let loose = BackendArrivalW3Keys.LooseOwner(discover: {
      try await context.shared.check()
      // No home recursion, Keychains, provider login stores or session-folder discovery.
      let roots = try knownRoots(paths: paths)
      return try BackendArrivalW3Keys.discovery(roots: roots, ports: .init(paths: paths, excluded: { path in
        if BackendArrivalKeys.excludedAuthentication(path) { return true }
        guard let local = try? paths.project(path) else { return true }
        let data = context.dataRoot.standardizedFileURL.path
        return local == data || local.hasPrefix(data + "/")
      }))
    }, capture: BackendArrivalW3Keys.capturePorts(paths: paths,
      disposition: { _ in
        // S2 exposes final file authority, but no current loose-key mark/choice reader.
        // Preserve known Cloud heads until that real capability is supplied; never guess required.
        throw Unavailable.looseMarks
      }, seal: { location in
        try await secrets.captureFile(location, paths: paths, authority: authority)
      }, identity: { location, material in
        try await secrets.originalFile(location, material: material, deviceId: context.shared.device.deviceId, paths: paths)
      }), place: .init(paths: paths, disposition: { _ in throw Unavailable.looseMarks }, retain: { record in
        try await secrets.retain(.file(record))
      }, commit: { record, _ in
        try await secrets.commitFile(record, paths: paths, authority: authority)
      }), withWriter: { _ in
        // Do not fabricate an async reservation from the synchronous S2 placement callback.
        throw Unavailable.looseWriter
      })
    let manual = BackendArrivalComposition.ManualAccess(owners: {
      var owners = try await signing.manual.owners()
      for owner in logicalOwners {
        let source = owner.owner.store.sourceId
        guard owners[source] == nil else { throw ArrivalFailure.unavailable }
        owners[source] = owner.owner.store
      }
      return owners
    }, contents: signing.manual.contents, open: signing.manual.open, useVersion: signing.manual.useVersion)
    return .init(loose: loose, signing: signing.signing, provisioning: signing.provisioning,
      logical: logicalOwners, known: {
        guard NativeCloudSyncChoices.isOn(.secrets, dataRoot: context.dataRoot) else { throw ArrivalFailure.featureDisabled }
        _ = try await graph.activateArrivalOwners()
        var values = try await secrets.known()
        for store in try await graph.arrivalOwners().2 where store.domain != .browserPassword {
          if let saved = store as? BackendProjectSecretFilesSavedDeleteOwner {
            values += try await saved.arrivalKnown().map { .logical($0) }
          } else if let project = store as? BackendProjectSecretFilesStore {
            values += try await project.arrivalKnown().map { .logical($0) }
          }
        }
        return values
      }, open: { try await secrets.open($0) }, retain: { package in
        for material in package.materials {
          try await secrets.retainOriginal(material.sealed, bytes: material.bytes, keyEpoch: package.value.epoch)
        }
        if case .logical(let original) = package.value,
          let owner = logicalOwners.first(where: { $0.owner.store.sourceId == original.record.sourceId }) {
          if let saved = owner.owner.store as? BackendProjectSecretFilesSavedDeleteOwner { try await saved.arrivalRetain(original) }
          else if let project = owner.owner.store as? BackendProjectSecretFilesStore { try await project.arrivalRetain(original) }
          else { throw BackendArrivalW3Keys.Failure.ownerUnavailable }
        } else { try await secrets.retain(package.value) }
      }, disposition: { value in
        if !NativeCloudSyncChoices.isOn(.secrets, dataRoot: context.dataRoot) { return .syncOff }
        if case .logical(let record) = value,
          let owner = logicalOwners.first(where: { $0.owner.store.sourceId == record.record.sourceId }) {
          return try await owner.disposition(record)
        }
        switch value {
        case .signing(let record): return try await signing.signing.place.disposition(record)
        case .provisioning(let record): return try await signing.provisioning.place.disposition(record)
        case .file, .logical: throw Unavailable.looseMarks
        }
      }, entryDisposition: { entry in
        guard NativeCloudSyncChoices.isOn(.secrets, dataRoot: context.dataRoot) else { return .syncOff }
        if let source = entry.payload.raw["logicalSource"].string,
          let record = entry.payload.raw["logicalRecord"].string,
          let owner = logicalOwners.first(where: { $0.owner.store.sourceId == source }) {
          let state: BackendArrivalKeys.LocalState
          if let saved = owner.owner.store as? BackendProjectSecretFilesSavedDeleteOwner { state = try await saved.arrivalDisposition(record) }
          else if let project = owner.owner.store as? BackendProjectSecretFilesStore { state = try await project.arrivalDisposition(record) }
          else { throw BackendArrivalW3Keys.Failure.ownerUnavailable }
          switch state {
          case .required: return .required
          case .notOnThisDevice: return .notOnThisDevice
          case .onlyOnThisDevice: return .onlyOnThisDevice
          case .syncOff: return .syncOff
          }
        }
        let state: BackendArrivalKeys.LocalState
        if let record = try? BackendArrivalSigning.Record.decode(entry.payload),
          record.identity.recordId == entry.recordId, record.identity.versionId == entry.versionId {
          state = try await signing.signing.place.disposition(record)
        } else if let record = try? BackendArrivalProvisioning.Record.decode(entry.payload),
          record.key.identity.recordId == entry.recordId, record.key.identity.versionId == entry.versionId {
          state = try await signing.provisioning.place.disposition(record)
        } else { throw BackendArrivalW3Keys.Failure.ownerUnavailable }
        switch state {
        case .required: return .required
        case .notOnThisDevice: return .notOnThisDevice
        case .onlyOnThisDevice: return .onlyOnThisDevice
        case .syncOff: return .syncOff
        }
      }, catalog: { index, result in
        try await secrets.catalog(index, result: result)
        for store in try await graph.arrivalOwners().2 where store.domain != .browserPassword {
          if let saved = store as? BackendProjectSecretFilesSavedDeleteOwner { try await saved.arrivalCatalog(index) }
          else if let project = store as? BackendProjectSecretFilesStore { try await project.arrivalCatalog(index) }
        }
      }, changes: {
        let subscription = try await graph.arrivalSubscription()
        let stream = subscription.events
        let (events, continuation) = AsyncStream<Void>.makeStream()
        let task = Task {
          for await _ in stream { if Task.isCancelled { break }; continuation.yield(()) }
          continuation.finish()
        }
        return .init(events: events, stop: {
          task.cancel(); await task.value; continuation.finish()
          await graph.endArrivalSubscription(subscription.id)
        })
      }, detach: {}, manual: manual, toolScope: { call, arguments in
        let scope = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: arguments)
        // Provider/folder grants cannot be mapped from a logical secret without its actual owner.
        guard scope.subject == context.shared.subject, scope.projects == nil, scope.folders == nil, scope.providers == nil else { throw ArrivalFailure.unavailable }
        var ids: Set<String> = []
        for owner in logicalOwners { for value in try await knownLogical(owner.owner.store) { ids.insert(value.identity.recordId) } }
        return .init(revision: scope.revision, records: ids)
      }, toolRetry: { call, expected in
        let scope = try await NativeArrivalB10Bindings.callerScope(context, call: call, arguments: .object([]))
        guard scope.subject == context.shared.subject, scope.revision == expected.revision, scope.projects == nil, scope.folders == nil,
          scope.providers == nil else { throw ArrivalFailure.unavailable }
        try await context.shared.check()
        await context.shared.engine.sourceChanged("keys")
      }, finalMutationCheck: {
        guard NativeCloudSyncChoices.isOn(.secrets, dataRoot: context.dataRoot) else { throw ArrivalReceiveFailure.ownerBusy }
      }, mutationFences: [graphFence])
  }
  nonisolated private static func knownLogical(_ store: any CloudSecretsLogicalStore) async throws -> [BackendArrivalW3Keys.Logical] {
    if let saved = store as? BackendProjectSecretFilesSavedDeleteOwner { return try await saved.arrivalKnown() }
    if let project = store as? BackendProjectSecretFilesStore { return try await project.arrivalKnown() }
    throw BackendArrivalW3Keys.Failure.ownerUnavailable
  }
  nonisolated private static func knownRoots(paths: BackendArrivalPaths) throws -> [String] {
    var roots: [String] = []
    for anchor in paths.anchors {
      if anchor.identity.anchor == .home {
        for suffix in [".ssh", ".aws/credentials", ".kube/config", ".netrc", ".npmrc", ".pypirc", ".git-credentials"] {
          let root = URL(fileURLWithPath: anchor.localPath).appendingPathComponent(suffix).path
          if try BackendArrivalKeys.Disk.node(root) != .missing { roots.append(root) }
        }
      } else if anchor.identity.anchor == .project { roots.append(anchor.localPath) }
    }
    return roots
  }
}
