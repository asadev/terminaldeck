import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// S8 borrows the enabled account's source owners. Construction starts no reader, session or scan.
@MainActor
enum NativeArrivalB6Chats {
  static func make(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW4AI.Authority,
    secrets: BackendArrivalB3SecretAccess) async throws -> BackendArrivalB6ChatPorts {
    try await admitted(context)
    try validate(authority, subject: context.shared.subject, lifetime: context.shared.lifetime)
    try await authority.check()
    guard let production = context.owners?.production, production.sessions != nil,
      production.sessionChats != nil, let keeper = NativeCloudChats.shared.deleteOwner,
      let reader = NativeWhatsAppEngineBox.shared.engine else { throw ArrivalFailure.unavailable }
    let registry = production.root.registry
    let archive = try await production.arrivalConversationArchive(context)
    let hoot = try production.arrivalHootChatStore(context)
    let content = try await context.shared.engine.arrivalContent()
    let paths = try await NativeArrivalB1Files.paths(context)
    let providerCapture = try await archive.arrivalCapture(paths: paths, secrets: secrets,
      content: content, authority: authority)
    let appCapture = try await BackendCloudBrainAppChats.arrivalCapture(context: context.shared,
      hoot: hoot, content: content)
    let providerPlace = try await NativeArrivalProviderChatOwners.placement(context,
      authority: authority, archive: archive, secrets: secrets)
    let appPlace = try await NativeArrivalAppChatOwners.placement(context,
      authority: authority, secrets: secrets)
    _ = try await keeper.arrivalRawKeeper(content: content, lifetime: context.shared.lifetime)
    let manual = BackendArrivalComposition.ManualAccess(owners: { [:] },
      contents: { throw BackendArrivalB6Unavailable.rawKeeperTransactions },
      open: { _, _ in throw BackendArrivalB6Unavailable.rawKeeperTransactions },
      useVersion: { _, _ in throw BackendArrivalB6Unavailable.rawKeeperTransactions })
    let settings = try await reader.arrivalSettingsOwner()
    let whatsapp = Self.whatsapp(reader: reader, settings: settings, authority: authority)
    try await authority.check()
    return assemble(authority: authority, chatsCapture: providerCapture, chatsPlace: providerPlace,
      appCapture: appCapture, appPlace: appPlace, sessionRows: { try await sessionRows(context) },
      whatsApp: whatsapp, withSessionMove: { record, arrived in
        try await authority.call {
          try await reader.arrivalWithMove(record, authority: authority) { local in
            guard let row = record.identity.row else { throw BackendArrivalAppChats.Failure.invalidRecord }
            try CloudArrivalWire.stableId(local)
            let move = NativeArrivalB6MoveScope.Move(reader: reader, authority: authority,
              cloud: row.id, local: local, name: row.name)
            try await NativeArrivalB6MoveScope.$current.withValue(move) {
              try await arrived(local)
            }
          }
        }
      }, observe: {
        try await observation(registry: registry, authority: authority)
      }, manual: manual)
  }

  private static func admitted(_ context: NativeArrivalWaveContext) async throws {
    try admission(enabled: context.shared.capabilities.enabled, entitled: context.shared.capabilities.storageEntitled,
      ownersAvailable: context.owners != nil)
    try await context.shared.check()
  }

  nonisolated static func admission(enabled: Bool, entitled: Bool, ownersAvailable: Bool) throws {
    guard enabled, entitled, ownersAvailable else { throw ArrivalFailure.unavailable }
  }

  nonisolated static func validate(_ authority: BackendArrivalW4AI.Authority, subject: String,
    lifetime: CloudArrivalWriteLifetime) throws {
    guard authority.subject == subject, authority.lifetime === lifetime else { throw ArrivalFailure.unavailable }
    try authority.checkSynchronous()
  }

  /// B1 calls this without constructing W4. Only actual registered project roots enter the cut.
  static func projectOwnership(_ context: NativeArrivalWaveContext) async throws
    -> (@Sendable (PortablePath, BackendArrivalProjects.Node) throws -> Bool) {
    try await admitted(context)
    guard let production = context.owners?.production else { throw ArrivalFailure.unavailable }
    let authority = BackendArrivalW4AI.Authority(subject: context.shared.subject,
      deviceId: context.shared.device.deviceId, lifetime: context.shared.lifetime,
      check: { try await context.shared.check() })
    let archive = try await production.arrivalConversationArchive(context)
    let hoot = try production.arrivalHootChatStore(context)
    let paths = try await NativeArrivalB1Files.paths(context)
    let provider = try await archive.arrivalOwnershipRoots(authority: authority)
    let appOwner = try await hoot.arrivalCaptureOwner(subject: context.shared.subject, lifetime: context.shared.lifetime)
    let app = try await appOwner.ownershipRoots()
    let check = try production.arrivalChatOwnershipCheck(context)
    let task = Task.detached {
      try await NativeArrivalB6OwnershipCut.unfiltered(paths: paths, provider: provider.roots,
        app: app.roots, containers: provider.containers, lifetime: context.shared.lifetime,
        check: { try check(); try app.check() })
    }
    let cut = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    try await context.shared.check()
    return { path, node in try cut.owns(path, node: node) }
  }

  static func sessionRows(_ context: NativeArrivalWaveContext) async throws -> [BackendArrivalAppChats.SessionRow] {
    try await admitted(context)
    guard let production = context.owners?.production, let sessions = production.sessions,
      let chats = production.sessionChats else { throw ArrivalFailure.unavailable }
    let cloud = try NativeCloudChats.shared.arrivalSessionRows()
    let names = NativeSessionNames.shared.names
    let cut = try await sessions.arrivalSessionRows(chats: chats, cloud: cloud, names: names)
    try await context.shared.check()
    guard names == NativeSessionNames.shared.names, cloud == (try NativeCloudChats.shared.arrivalSessionRows()) else {
      throw BackendArrivalChats.Failure.changedSource
    }
    return cut.rows
  }

  static func whatsApp(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW4AI.Authority) async throws -> BackendArrivalAppChats.WhatsAppPorts {
    try await admitted(context)
    try validate(authority, subject: context.shared.subject, lifetime: context.shared.lifetime)
    guard let reader = NativeWhatsAppEngineBox.shared.engine else { throw ArrivalFailure.unavailable }
    let settings = try await reader.arrivalSettingsOwner()
    return whatsapp(reader: reader, settings: settings, authority: authority)
  }

  nonisolated static func whatsapp(reader: BackendWhatsAppAgents, settings: BackendWhatsAppSettingsStore,
    authority: BackendArrivalW4AI.Authority) -> BackendArrivalAppChats.WhatsAppPorts {
    .init(merge: { record, stamp in
      try await authority.call { try await settings.arrivalWinningRecord(record, modifiedAt: stamp) }
    }, sessionArrived: { cloud, local, name in
      try NativeArrivalB6MoveScope.require(reader: reader, authority: authority, cloud: cloud, local: local, name: name)
      try await authority.call { await reader.sessionArrived(cloudSessionID: cloud, sessionID: local, name: name) }
    }, readBack: { id in
      try await authority.call { try await settings.arrivalReadBack(id) }
    })
  }

  /// This assembly is also the injected-owner boundary used by scratch tests. Production supplies
  /// every port above; there are no defaults that can turn an absent owner into an empty account.
  nonisolated static func assemble(authority: BackendArrivalW4AI.Authority,
    chatsCapture: BackendArrivalChats.CapturePorts, chatsPlace: BackendArrivalChats.PlacePorts,
    appCapture: BackendArrivalAppChats.CapturePorts, appPlace: BackendArrivalAppChats.PlacePorts,
    sessionRows: @escaping @Sendable () async throws -> [BackendArrivalAppChats.SessionRow],
    whatsApp: BackendArrivalAppChats.WhatsAppPorts,
    withSessionMove: @escaping @Sendable (BackendArrivalAppChats.Record,
      @escaping @Sendable (String) async throws -> Void) async throws -> Void,
    observe: @escaping @Sendable () async throws -> BackendArrivalW4AI.Observation,
    manual: BackendArrivalComposition.ManualAccess) -> BackendArrivalB6ChatPorts {
    let provider = BackendArrivalChats.CapturePorts(paths: chatsCapture.paths, inventory: {
      try await authority.call {
        let cut = try await chatsCapture.inventory()
        try validate(cut)
        return cut
      }
    }, disposition: { id in try await authority.call { try await chatsCapture.disposition(id) } },
      open: { source in try authority.checkSynchronous(); return try chatsCapture.open(source) },
      store: { source, version, raw, offset, count, hash in
        try await authority.call {
          try validateOriginal(source.original, version: version, length: raw.length)
          let slice = try await chatsCapture.store(source, version, raw, offset, count, hash)
          try validateSlice(slice, count: count, hash: hash)
          return slice
        }
      })
    let app = BackendArrivalAppChats.CapturePorts(paths: appCapture.paths, sourceIds: appCapture.sourceIds,
      inventory: {
        try await authority.call {
          let cut = try await appCapture.inventory()
          try validate(cut, sourceIds: appCapture.sourceIds)
          return cut
        }
      }, disposition: { id in try await authority.call { try await appCapture.disposition(id) } },
      store: { source, version, raw, offset, count, hash in
        try await authority.call {
          try validateOriginal(source.original, version: version, length: raw.length)
          let slice = try await appCapture.store(source, version, raw, offset, count, hash)
          try validateSlice(slice, count: count, hash: hash)
          return slice
        }
      })
    return .init(chatsCapture: provider, chatsPlace: chatsPlace, appCapture: app, appPlace: appPlace,
      sessionRows: { try await authority.call { try BackendArrivalAppChats.sessionRows(await sessionRows()) } },
      whatsApp: whatsApp, withSessionMove: withSessionMove, observe: {
        try await authority.check()
        let made = try await observe()
        do { try await authority.check(); return made }
        catch { await made.cancel(); throw error }
      }, manual: manual)
  }

  nonisolated static func validate(_ cut: BackendArrivalChats.Inventory) throws {
    guard cut.complete, Set(cut.sources.map(\.recordId)).count == cut.sources.count else {
      throw BackendArrivalChats.Failure.incompleteInventory
    }
    for source in cut.sources {
      guard !source.sourceId.isEmpty, !source.homeId.isEmpty,
        source.file.bytes >= 0, CloudConversationEnumerator.safeRelative(source.file.relativePath) else {
        throw BackendArrivalChats.Failure.invalidRecord
      }
      try source.workingDirectory.validate()
      try validateOriginal(source.original, version: source.original?.versionId, length: source.file.bytes)
    }
  }

  nonisolated static func validate(_ cut: BackendArrivalAppChats.Inventory, sourceIds: Set<String>) throws {
    guard !sourceIds.isEmpty, cut.complete, cut.enumerated == sourceIds,
      Set(cut.sources.map { $0.identity.recordId }).count == cut.sources.count else {
      throw BackendArrivalAppChats.Failure.incompleteInventory
    }
    for source in cut.sources {
      guard sourceIds.contains(source.sourceId) else { throw BackendArrivalAppChats.Failure.incompleteInventory }
      try source.identity.validate()
      try validateOriginal(source.original, version: source.original?.versionId, length: source.length)
    }
  }

  nonisolated static func requireUnchanged(_ before: BackendArrivalChats.Inventory,
    _ after: BackendArrivalChats.Inventory, _ appBefore: BackendArrivalAppChats.Inventory,
    _ appAfter: BackendArrivalAppChats.Inventory, sourceIds: Set<String>) throws {
    try validate(before); try validate(after)
    try validate(appBefore, sourceIds: sourceIds); try validate(appAfter, sourceIds: sourceIds)
    guard before.sources.count == after.sources.count, appBefore.sources.count == appAfter.sources.count else {
      throw BackendArrivalChats.Failure.changedSource
    }
    let providers = Dictionary(uniqueKeysWithValues: after.sources.map { ($0.recordId, $0) })
    for item in before.sources {
      guard let current = providers[item.recordId], item.homeId == current.homeId,
        item.sourceId == current.sourceId, item.original == current.original,
        item.file.stamp == current.file.stamp, item.file.root.directory == current.file.root.directory,
        item.file.relativePath == current.file.relativePath, item.file.root.profileIDs == current.file.root.profileIDs,
        item.workingDirectory == current.workingDirectory else { throw BackendArrivalChats.Failure.changedSource }
    }
    let apps = Dictionary(uniqueKeysWithValues: appAfter.sources.map { ($0.identity.recordId, $0) })
    for item in appBefore.sources {
      guard let current = apps[item.identity.recordId], item.identity == current.identity,
        item.original == current.original, item.owner == current.owner, item.sourceId == current.sourceId,
        item.relative == current.relative, item.length == current.length, item.modifiedAt == current.modifiedAt else {
        throw BackendArrivalAppChats.Failure.changedSource
      }
    }
  }

  nonisolated private static func validateOriginal(_ original: BackendArrivalChats.Original?,
    version: String?, length: Int64) throws {
    guard let original, original.versionId == version, original.byteLength == length else {
      throw BackendArrivalB6Unavailable.originalRevision
    }
  }

  nonisolated private static func validateSlice(_ slice: ArrivalSlice, count: Int, hash: String) throws {
    guard count > 0, slice.length.value == Int64(count), slice.sha256 == hash else {
      throw BackendArrivalChats.Failure.ownerVerification
    }
  }

  /// Subscribe to the existing ordered native fanout. Use its real app owner id: targeted events
  /// are intentionally invisible to a made-up observer owner. Cancellation removes only this token.
  nonisolated static func observation(registry: NativeChannelRegistry,
    authority: BackendArrivalW4AI.Authority) async throws -> BackendArrivalW4AI.Observation {
    try await authority.check()
    let pair = AsyncStream<BackendArrivalW4AI.Event>.makeStream(bufferingPolicy: .bufferingNewest(3))
    let subscription = try await registry.subscribeAll(ownerID: BackendCompositionRoot.appOwnerID) { event in
      do { try authority.checkSynchronous() } catch { return }
      guard !changedKinds(event.channel).isEmpty else { return }
      // A wake represents the whole S8 cut. The last three buffered events always cover all
      // three kinds even if a slow consumer misses intermediate wakes; the common batcher coalesces.
      for kind in ["chats", "app-chats", "memory"] { pair.continuation.yield(.sourceChanged(kind)) }
    }
    do { try await authority.check() }
    catch { await subscription.cancelAndWait(); pair.continuation.finish(); throw error }
    return .init(events: pair.stream, cancel: {
      await subscription.cancelAndWait()
      pair.continuation.finish()
    })
  }

  nonisolated static func changedKinds(_ channel: String) -> Set<String> {
    switch channel {
    case BackendSessionChats.event, "session:created", "session:renamed", "session:removed", "session:exit", "sessions:held", "session:switched":
      return ["chats", "app-chats"]
    case "settings:changed", "prefs:changed", "projects:changed", "proj:changed":
      return ["chats", "app-chats", "memory"]
    case "memory:changed": return ["memory"]
    default: return []
    }
  }
}

/// This witness does not acquire ownership. G23 has already acquired the real move/reader
/// transaction before it enters this callback, and retains it until the callback returns.
enum NativeArrivalB6MoveScope {
  struct Move: Sendable {
    let reader: BackendWhatsAppAgents
    let authority: BackendArrivalW4AI.Authority
    let cloud: String
    let local: String
    let name: String
  }
  @TaskLocal static var current: Move?
  static func require(reader: BackendWhatsAppAgents, authority: BackendArrivalW4AI.Authority,
    cloud: String, local: String, name: String) throws {
    guard let move = current, move.reader === reader, move.authority.lifetime === authority.lifetime,
      move.authority.subject == authority.subject, move.cloud == cloud, move.local == local,
      move.name == name else { throw BackendArrivalB6Unavailable.sessionMoveOwnership }
    try authority.checkSynchronous()
  }
}

/// Capture lists prove positives only. The unfiltered owner declarations additionally prove
/// negatives, without reading or admitting a suppressed original.
struct NativeArrivalB6OwnershipCut: Sendable {
  private let paths: BackendArrivalPaths
  private let lifetime: CloudArrivalWriteLifetime
  private let disk: BackendArrivalProjects.Disk
  private let nodes: [PortablePath: BackendArrivalProjects.Node]
  private var ownership: (@Sendable (URL) throws -> Bool)? = nil

  init(paths: BackendArrivalPaths, provider: BackendArrivalChats.Inventory,
    app: BackendArrivalAppChats.Inventory, lifetime: CloudArrivalWriteLifetime,
    disk: BackendArrivalProjects.Disk = .local) throws {
    try NativeArrivalB6Chats.validate(provider)
    try NativeArrivalB6Chats.validate(app, sourceIds: app.enumerated)
    self.paths = paths; self.lifetime = lifetime; self.disk = disk
    var expected: [PortablePath: Int64] = [:]
    for source in provider.sources {
      let path = try paths.export(source.file.root.directory.appendingPathComponent(source.file.relativePath).path)
      guard expected.updateValue(source.file.bytes, forKey: path) == nil else {
        throw BackendArrivalChats.Failure.invalidRecord
      }
    }
    for source in app.sources {
      try source.identity.validate()
      let path = try paths.export(Self.local(source.identity.file, paths: paths).path)
      guard path == source.identity.file, expected.updateValue(source.length, forKey: path) == nil else {
        throw BackendArrivalAppChats.Failure.invalidRecord
      }
    }
    var nodes: [PortablePath: BackendArrivalProjects.Node] = [:]
    for (path, bytes) in expected {
      try Task.checkCancellation(); try lifetime.check()
      let url = try Self.local(path, paths: paths)
      try disk.verifyRoot(url.deletingLastPathComponent())
      let node = try disk.node(url)
      guard node.type == .file, node.bytes == bytes else { throw BackendArrivalChats.Failure.changedSource }
      nodes[path] = node
    }
    self.nodes = nodes
  }

  static func unfiltered(paths: BackendArrivalPaths, provider: [CloudConversationRoot],
    app: BackendCloudBrainAppChats.ArrivalRoots, containers: [URL], lifetime: CloudArrivalWriteLifetime,
    check: @escaping @Sendable () throws -> Void) async throws -> Self {
    try check(); try lifetime.check()
    let disk = BackendArrivalProjects.Disk.local
    // Managed-home membership can change independently of a chat file. Retain its metadata cut.
    let containerNodes = try containers.map { url in
      try disk.verifyRoot(url)
      return (url, try disk.node(url))
    }
    let cursor = try CloudConversationEnumerator(roots: provider)
    var files: [(URL, Int64)] = []
    for root in provider { try disk.verifyRoot(root.directory) }
    while let file = try await cursor.next() {
      try check(); try lifetime.check()
      files.append((file.root.directory.appendingPathComponent(file.relativePath), file.bytes))
    }
    guard await cursor.completedSources() == Set(provider.map(\.sourceID)) else {
      throw BackendArrivalChats.Failure.incompleteInventory
    }
    // This is the owner's full metadata walk, before disposition/original capture. No open()
    // or original supplier runs, including for files withheld on this computer.
    let inventory = try await BackendArrivalAppChats.inventory(app.roots)
    guard inventory.complete, inventory.enumerated == app.sourceIds, !app.sourceIds.isEmpty else {
      throw BackendArrivalAppChats.Failure.incompleteInventory
    }
    for root in app.roots {
      try disk.verifyRoot(root.source.root.deletingLastPathComponent())
      if FileManager.default.fileExists(atPath: root.source.root.path) { try disk.verifyRoot(root.source.root) }
    }
    let bySource = Dictionary(uniqueKeysWithValues: app.roots.map { ($0.source.sourceId, $0.source.root) })
    files += try inventory.sources.map { source in
      guard let root = bySource[source.sourceId] else { throw BackendArrivalAppChats.Failure.incompleteInventory }
      let url = root.appendingPathComponent(source.relative)
      guard try paths.export(url.path) == source.identity.file else { throw BackendArrivalAppChats.Failure.invalidRecord }
      return (url, source.length)
    }
    var nodes: [PortablePath: BackendArrivalProjects.Node] = [:]
    for (url, bytes) in files {
      try check(); try lifetime.check(); try Task.checkCancellation()
      try disk.verifyRoot(url.deletingLastPathComponent())
      let node = try disk.node(url), path = try paths.export(url.path)
      guard node.type == .file, node.bytes == bytes, nodes.updateValue(node, forKey: path) == nil else {
        throw BackendArrivalChats.Failure.changedSource
      }
    }
    let result = Self(paths: paths, lifetime: lifetime, disk: disk, nodes: nodes, ownership: { url in
      try check()
      for (container, node) in containerNodes {
        try disk.verifyRoot(container)
        guard try disk.node(container) == node else { throw BackendArrivalChats.Failure.changedSource }
      }
      if app.owns(url) { return true }
      return provider.contains { root in
        let prefix = root.directory.standardizedFileURL.path + "/"
        guard url.path.hasPrefix(prefix) else { return false }
        let relative = String(url.path.dropFirst(prefix.count))
        if let single = root.singleFile { return relative == single }
        let parts = relative.split(separator: "/")
        return !parts.contains("memory") && !parts.contains(".git")
      }
    })
    try check(); try lifetime.check()
    return result
  }

  private init(paths: BackendArrivalPaths, lifetime: CloudArrivalWriteLifetime,
    disk: BackendArrivalProjects.Disk, nodes: [PortablePath: BackendArrivalProjects.Node],
    ownership: @escaping @Sendable (URL) throws -> Bool) {
    self.paths = paths; self.lifetime = lifetime; self.disk = disk; self.nodes = nodes
    self.ownership = ownership
  }

  private static func local(_ path: PortablePath, paths: BackendArrivalPaths) throws -> URL {
    try path.validate()
    guard let anchor = paths.anchors.first(where: { $0.identity.anchor == path.anchor &&
      $0.identity.projectId == path.projectId && $0.identity.rootId == path.rootId }) else {
      throw ArrivalPathFailure.unknownRoot
    }
    _ = try paths.export(anchor.localPath)
    return path.segments.reduce(URL(fileURLWithPath: anchor.localPath)) { $0.appendingPathComponent($1) }
  }

  func owns(_ path: PortablePath, node: BackendArrivalProjects.Node) throws -> Bool {
    try lifetime.check(); try Task.checkCancellation()
    let url = try Self.local(path, paths: paths)
    // Both raw owners admit regular files only. W1 still owns directory/link/runtime handling.
    guard node.type == .file else { return false }
    let owned = try ownership?(url)
    guard let expected = nodes[path] else {
      guard let owned else { throw BackendArrivalChats.Failure.incompleteInventory }
      try disk.verifyRoot(url.deletingLastPathComponent())
      guard try disk.node(url) == node else { throw BackendArrivalChats.Failure.changedSource }
      return owned
    }
    guard owned != false else { throw BackendArrivalChats.Failure.changedSource }
    try disk.verifyRoot(url.deletingLastPathComponent())
    guard expected == node, try disk.node(url) == expected else { throw BackendArrivalChats.Failure.changedSource }
    return true
  }
}
