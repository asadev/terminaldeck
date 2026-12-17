import Foundation
import TerminalDeckNativeCore

public enum BackendArrivalSourceRuntime {
  public static func changedKinds(channel: String) -> Set<String> {
    switch channel {
    case "settings:changed", "prefs:changed": return ["settings"]
    case "tasks:changed", "ags:changed", "agents-profile:changed": return ["tasks", "seats"]
    case "memory:changed": return ["memory"]
    case "projects:changed", "proj:changed": return ["projects", "project-folders", "rules"]
    default: return []
    }
  }
  public static func attach(_ context: BackendArrivalComposition.AttachmentContext,
    identity: BackendCloudAccountIdentity) async throws -> BackendArrivalSourceBatch {
    try await check(context)
    try await context.engine.prepareArrivalContent(context)
    let routes = await context.engine.routes, sender = await context.engine.sender
    let journal = await context.engine.journal, unlock = await context.engine.unlock
    let cache = BackendArrivalPackedMap(directory: context.directory.appendingPathComponent("packed"), lifetime: context.lifetime)
    let packer = BackendArrivalBatcher(subject: context.subject, deviceId: context.device.deviceId, ports: .init(
      check: { try await check(context) }, key: { try await unlock.rootKey(storageClass: $0, keyEpoch: $1) },
      sign: { bytes in
        try await check(context)
        let signature = try await identity.signDevicePayload(bytes, deviceId: context.device.deviceId)
        try await check(context); return CloudSecretsCrypto.encode(signature)
      }, read: { entry, offset, maximum in
        try await check(context)
        let bytes = try await routes.read(entry: entry, offset: offset, maximumBytes: maximum)
        try await check(context)
        return bytes
      }, send: { bundle, priority in
        try await check(context)
        guard bundle.descriptor.parts.count == 1, let part = bundle.descriptor.parts.first else { throw ArrivalFailure.invalidLayout }
        try await journal.stage(bundleId: bundle.descriptor.bundleId, part: part, ciphertext: bundle.ciphertext)
        _ = try await sender.send(descriptor: bundle.descriptor, priority: priority)
      }, stage: { bundle, priority in
        try await check(context)
        guard let part = bundle.descriptor.parts.first else { throw ArrivalFailure.invalidLayout }
        try await journal.stage(bundleId: bundle.descriptor.bundleId, part: part, ciphertext: bundle.ciphertext)
        _ = try await journal.save(account: context.subject, descriptor: bundle.descriptor, priority: priority)
      }, resume: { id in try await check(context); _ = try await sender.resume(bundleId: id) },
      cached: { try await cache.read($0) }, save: { try await cache.save($0, $1) }))
    let reporter = BackendArrivalE2UploadReporting(changed: { [weak engine = context.engine] status in
      await engine?.recordSourceStatus(status)
    })
    let capturePorts = CapturePorts(subject: context.subject, check: { try await context.check() },
      projects: { try await routes.projects() }, snapshot: { try await routes.snapshot(projectId: $0, kind: $1) })
    let batchPorts = BackendArrivalSourceBatch.Ports(check: { try await check(context) },
      known: { await context.engine.catalog?.entries }, capture: { changes in
        let scope = BackendArrivalSourceBatch.retryScope
        let entries = try await capture(changes, scope: scope, ports: capturePorts)
        if scope != nil {
          // G77 installs the original caller during capture only. Finish every source byte
          // read here, before returning, so the later account pack pass cannot read it wider.
          let packed = try await packer.pack(entries, known: [])
          try await check(context)
          return packed
        }
        return entries
      }, pack: { entries, known in
        try await check(context)
        let packed = try await packer.pack(entries, known: known)
        try await check(context)
        return packed
      }, publish: {
        try await check(context)
        _ = try await context.engine.publish($0)
        try await check(context)
      })
    let batch = BackendArrivalSourceBatch(ports: reporter.wrapping(batchPorts))
    try await context.engine.bindSourceEvents { await batch.changed($0) }
    try await context.engine.attach(.init(id: "catalog-source-events", start: {
      try await replay(context, batch: batch)
    }, event: { type in
      if type == "hello" || type == "sources.ready" { try await replay(context, batch: batch) }
    }, stop: { await batch.stop(); await reporter.stop() }))
    return batch
  }

  /// G35 proves the current original grant. The TaskLocal only carries it; it grants nothing.
  static func checkScope(_ scope: BackendArrivalB10Scope, subject: String) throws {
    try Task.checkCancellation()
    guard scope.subject == subject else { throw ArrivalFailure.identityMismatch }
    try scope.withCurrentGrant {}
  }
  private static func check(_ context: BackendArrivalComposition.AttachmentContext) async throws {
    try await context.check()
    if let scope = BackendArrivalSourceBatch.retryScope { try checkScope(scope, subject: context.subject) }
  }

  static func replay(_ context: BackendArrivalComposition.AttachmentContext,
    batch: BackendArrivalSourceBatch) async throws {
    try await check(context)
    let kinds = try await context.engine.routes.sourceKinds()
    try await check(context)
    for kind in kinds.sorted() {
      try await check(context)
      await batch.changed(.init(projectId: nil, kind: kind))
    }
  }

  /// Injectable outside IO around the real routing pass. This owns no source or retry state.
  struct CapturePorts: Sendable {
    let subject: String
    let check: @Sendable () async throws -> Void
    let projects: @Sendable () async throws -> [String]?
    let snapshot: @Sendable (String?, String) async throws -> ArrivalSourceSnapshot
  }
  static func capture(_ changes: Set<ArrivalSourceChange>, scope: BackendArrivalB10Scope?,
    ports: CapturePorts) async throws -> [ArrivalEntry] {
    func check() async throws {
      try await ports.check()
      if let scope { try checkScope(scope, subject: ports.subject) }
    }
    try await check()
    guard !changes.isEmpty else { throw ArrivalFailure.invalidWire }
    let restricted = scope.map { $0.projects != nil || $0.folders != nil || $0.providers != nil } ?? false
    let kinds = Set(changes.map(\.kind))
    // G2/G61 are the scoped snapshot owners. Another kind needs its actual pre-read owner
    // capability; filtering an account snapshot here would disclose outside the caller's reach.
    if restricted {
      let scopedKinds: Set<String> = ["rules", "projects", "project-folders", "cloud-folder", "artifacts", "code"]
      guard kinds.isSubset(of: scopedKinds), scope?.projects != nil else {
        throw NativeRPCError(code: "scope-unavailable", message: "This source has no scoped owner capture capability.")
      }
    }
    let projects: [String]
    if restricted { projects = scope?.projects?.sorted() ?? [] }
    else if changes.contains(where: { $0.projectId == nil }) {
      guard let registered = try await ports.projects() else { throw ArrivalReceiveFailure.incompleteScan }
      projects = registered
    } else { projects = Set(changes.compactMap(\.projectId)).sorted() }
    try await check()
    guard Set(projects).count == projects.count else { throw ArrivalFailure.invalidWire }
    for project in projects { try CloudArrivalWire.stableId(project) }
    var entries: [ArrivalEntry] = []
    for kind in kinds.sorted() {
      let values = changes.filter { $0.kind == kind }
      let selections: [String?]
      if values.contains(where: { $0.projectId == nil }) {
        // The nil partition is still routed through G2's scope-aware root owner. No registry
        // or account inventory is read to derive a restricted caller's project selection.
        selections = [nil] + projects.sorted().map(Optional.some)
      } else {
        let selected = Set(values.compactMap(\.projectId))
        guard !restricted || selected.isSubset(of: Set(projects)) else {
          throw NativeRPCError(code: "not-granted", message: "That project is outside this caller's current grant.")
        }
        selections = selected.sorted().map(Optional.some)
      }
      for project in selections {
        try await check()
        let snapshot = try await ports.snapshot(project, kind)
        try await check()
        guard snapshot.scanComplete else { throw ArrivalReceiveFailure.incompleteScan }
        for try await entry in snapshot.entries {
          try await check()
          try entry.validate()
          guard entry.kind == kind, entry.projectId == project else { throw ArrivalFailure.invalidWire }
          entries.append(entry)
        }
        try await check()
      }
    }
    return entries
  }

}
