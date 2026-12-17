import CryptoKit
import Darwin
import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// G03 extends the retained B5 factory. It installs no resolver and constructs
/// no account, installer, secrets graph, sender, cache or manual Bin owner.
@MainActor
enum NativeArrivalSharedAIOwners {
  enum Unavailable: Error, Equatable, Sendable {
    case inactive, profileReservation, providerEvidence, programOriginalInventory
    case programConsent, programFinalReservation, settingsSourcePolicy
    case undeclaredDocument, changed, invalidAsset
  }

  static func make(_ context: NativeArrivalWaveContext,
    authority: BackendArrivalW4AI.Authority,
    secrets: BackendArrivalB3SecretAccess) async throws -> NativeArrivalB5AI.SharedOwners {
    // In particular, no provider factory, profile, key or filesystem read on
    // off/free/legacy/absent-owner paths.
    try admission(context, authority: authority)
    try await context.shared.check(); try await authority.check()
    guard let production = context.owners?.production, let sessions = production.sessions,
      let settings = production.agentSettings?.store, let security = production.authority else { throw Unavailable.inactive }
    #if TD_HOST_ACCOUNT_BRIDGE
    // The legacy read facade is not a root writer. Never create a second native
    // profile store beside the live host merely to obtain a lease.
    guard let profiles = sessions.profiles as? BackendAccountProfileStore,
      let signIn = sessions.signIn as? BackendAppAccountSignInService else { throw Unavailable.profileReservation }
    #else
    let profiles = sessions.profiles
    let signIn = sessions.signIn
    #endif
    #if TD_HOST_ACCOUNT_BRIDGE
    guard let hooks = sessions.hookInstallation else { throw Unavailable.profileReservation }
    #else
    let hooks = sessions.hookInstallation
    #endif
    let declarations = await hooks.arrivalDeclarations()
    let files = try await NativeArrivalB1Files.fileAuthority(context)
    let paths = try await NativeArrivalB1Files.paths(context)
    let content = try await context.shared.engine.arrivalContent()
    let stage = try await context.shared.engine.arrivalReceiveStage()
    let rpc = try security.localContext()
    let adapter = Adapter(context: context, authority: authority, profiles: profiles,
      settings: settings, files: files, paths: paths, secrets: secrets, content: content, stage: stage, declarations: declarations)
    return .init(entries: .init(current: { try await adapter.current() },
      settingsEntry: { try await adapter.entry($0) }, settingsRecord: BackendAGSCodec.arrivalSettingsRecord,
      programInventory: {
        // G50 exposes only manualAccess/W8, not active original manifests.
        // A manual/Bin scan or installed-version guess is not a source adapter.
        throw Unavailable.programOriginalInventory
      }, programManifest: { entry in
        try entry.validate()
        guard entry.kind == "ai-programs", entry.removed == nil else { throw BackendArrivalW4AI.Failure.invalidEntry }
        let bytes = try CloudWire.canonical(entry.payload)
        guard entry.rawBytes.value == Int64(bytes.count), entry.rawSha256 == CloudSyncBytes.hash(bytes) else {
          throw CloudFailure.checksumMismatch
        }
        let manifest = try JSONDecoder().decode(BackendArrivalPrograms.Manifest.self, from: bytes)
        try BackendArrivalPrograms.validate(manifest)
        return manifest
      }), bytes: .init(read: { try await adapter.read($0, offset: $1.value, maximum: $2) },
        stage: { try await adapter.begin($0) }, write: { try await adapter.write($0, offset: $1.value, bytes: $2) },
        verify: { try await adapter.verify($0) }, abandon: { try await adapter.abandon($0) }, cancel: { await adapter.stop() }),
      additionalSettings: { try await adapter.additionalSettings() }, material: { try await secrets.material(reference: $0) },
      captureAsset: { try await adapter.captureAsset($0) }, placeAsset: { try await adapter.placeAsset($0) },
      readAsset: { try await adapter.readAsset($0) }, retainSettings: { original in
        try settings.arrivalRetainOriginal(original, subject: authority.subject, authority: authority)
      }, programDisposition: { manifest in
        let entries = try await adapter.current()
        let matching = try entries.filter { $0.kind == "ai-programs" }.filter {
          let bytes = try CloudWire.canonical($0.payload)
          return try JSONDecoder().decode(BackendArrivalPrograms.Manifest.self, from: bytes).toolId == manifest.toolId
        }
        guard matching.count == 1, let entry = matching.first else { throw Unavailable.programOriginalInventory }
        switch try await context.shared.engine.records.disposition(entry) {
        case .required: return .required
        case .notOnThisDevice: return .notOnThisDevice
        case .onlyOnThisDevice, .syncOff: return .syncOff
        }
      }, authorizeInstall: { _, originalRPC in
        try await authority.check()
        if let originalRPC { try security.authorizeMutation(originalRPC) }
        // Automatic execution is allowed by the authenticated enabled lifetime;
        // an interactive call retains its original approved RPC.
        return true
      }, consent: { request in
        try await authority.check()
        guard !request.manifest.requiresOSConsent else { throw Unavailable.programConsent }
        return .satisfied
      }, installerMutation: { _, _ in
        // G48 performs verified execution; the B5 closure here has no async
        // artifact/target reservation handoff. Do not run an unreserved callback.
        throw Unavailable.programFinalReservation
      }, disposition: { try await context.shared.engine.records.disposition($0) },
      signInRequirements: {
        try await authority.check()
        return try await BackendArrivalProviderEvidence.requirements(owner: signIn, entries: $0, rpc: rpc)
      }, providerObservation: {
        try await BackendArrivalProviderEvidence.observation(owner: signIn, lifetime: authority.lifetime)
      }, lifecycle: { type in
        try await authority.check()
        // Forward real lifecycle input only. Provider completion is supplied by
        // G53's observation, not inferred from an installer or a signed-out row.
        return type == "sources.ready" ? [.sourceChanged("ai-settings"), .sourceChanged("ai-programs")] : []
      }, settingsManual: nil, programsManual: nil)
  }

  static func admission(_ context: NativeArrivalWaveContext, authority: BackendArrivalW4AI.Authority) throws {
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      context.owners != nil, context.shared.subject == authority.subject,
      context.shared.lifetime === authority.lifetime,
      context.shared.device.deviceId == authority.deviceId else { throw Unavailable.inactive }
    try authority.checkSynchronous()
  }

  /// Reusable root entry for G02/G43/G49/G50 callers. The actual profile owner
  /// supplies both the inventory cut and the ordinary-writer exclusion.
  static func roots(_ context: NativeArrivalWaveContext) async throws -> BackendAccountProfileStore.ArrivalRootsCut {
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      let sessions = context.owners?.production.sessions else { throw Unavailable.inactive }
    try await context.shared.check()
    #if TD_HOST_ACCOUNT_BRIDGE
    guard let profiles = sessions.profiles as? BackendAccountProfileStore else { throw Unavailable.profileReservation }
    #else
    let profiles = sessions.profiles
    #endif
    return try await profiles.arrivalRoots()
  }

  private actor Adapter {
    let context: NativeArrivalWaveContext
    let authority: BackendArrivalW4AI.Authority
    let profiles: BackendAccountProfileStore
    let settings: BackendAGSStore
    let files: BackendArrivalB1FileAuthority
    let paths: BackendArrivalPaths
    let secrets: BackendArrivalB3SecretAccess
    let content: BackendArrivalOriginalContent
    let stage: ArrivalPinnedRangeStage
    let declarations: @Sendable (BackendArrivalAISettings.Source, URL) throws -> [BackendArrivalAISettings.Binding]
    var stages: [String: (entry: ArrivalEntry, handle: String)] = [:]
    var verified: [String: ArrivalEntry] = [:]
    var stopped = false
    let operations = OperationDrain()
    var stopTask: Task<Void, Never>?
    var starting = Set<String>()

    func enter() throws { try operations.enter() }
    func leave() { operations.leave() }

    init(context: NativeArrivalWaveContext, authority: BackendArrivalW4AI.Authority,
      profiles: BackendAccountProfileStore, settings: BackendAGSStore, files: BackendArrivalB1FileAuthority,
      paths: BackendArrivalPaths, secrets: BackendArrivalB3SecretAccess,
      content: BackendArrivalOriginalContent, stage: ArrivalPinnedRangeStage,
      declarations: @escaping @Sendable (BackendArrivalAISettings.Source, URL) throws -> [BackendArrivalAISettings.Binding]) {
      self.context = context; self.authority = authority; self.profiles = profiles
      self.settings = settings; self.files = files; self.paths = paths; self.secrets = secrets
      self.content = content; self.stage = stage; self.declarations = declarations
    }
    func check() async throws {
      guard !stopped else { throw CancellationError() }
      try await context.shared.check(); try await authority.check()
      guard !stopped else { throw CancellationError() }
    }
    func current() async throws -> [ArrivalEntry] {
      try enter(); defer { leave() }
      try await check()
      let local = try await settings.arrivalEntries(subject: authority.subject)
      let catalog = await context.shared.engine.catalog
      // No remote catalog is distinct from an empty complete catalog. Local
      // AGS originals can still be captured before the first publication.
      var values = Dictionary(uniqueKeysWithValues: (catalog?.entries ?? []).filter {
        BackendArrivalW4AI.Runtime.owns($0) && $0.removed == nil
      }.map { ($0.kind + "\0" + $0.recordId, $0) })
      for entry in local {
        let key = entry.kind + "\0" + entry.recordId
        if let remote = values[key], remote.versionId != entry.versionId,
          !entry.parents.contains(remote.versionId) { continue }
        values[key] = entry
      }
      try await check()
      return values.values.sorted { ($0.kind, $0.recordId) < ($1.kind, $1.recordId) }
    }
    func entry(_ record: BackendArrivalAISettings.Record) async throws -> ArrivalEntry {
      try enter(); defer { leave() }
      try await check()
      var material: [String: BackendArrivalKeys.Sealed] = [:]
      for reference in record.secretRefs { material[reference] = try await secrets.material(reference: reference) }
      let projection: BackendArrivalDeclaredFields.Projection?
      if let original = record.original {
        let sealed = try await secrets.material(reference: original.reference)
        let raw = try await secrets.open(sealed)
        guard CloudSyncBytes.hash(raw) == original.sha256, Int64(raw.count) == Int64(original.bytes) else {
          throw CloudFailure.checksumMismatch
        }
        // Declarations are the actual JSON/TOML format owner's stamped fields;
        // this adapter never classifies a field by spelling its name.
        let projected = try await BackendArrivalDeclaredFields.project(bytes: raw, format: record.format,
          declarations: record.fields, secrets: secrets)
        let restored = try await BackendArrivalDeclaredFields.restore(projected, format: record.format, secrets: secrets)
        guard try BackendArrivalAISettings.Fields.parse(restored, format: record.format).values
          == BackendArrivalAISettings.Fields.parse(raw, format: record.format).values else { throw CloudFailure.checksumMismatch }
        projection = projected
      } else { projection = nil }
      let result: ArrivalEntry
      if let accepted = verified[record.recordId] {
        if try BackendAGSCodec.arrivalSettingsRecord(accepted) == record { result = accepted }
        else {
          let prior = try await settings.arrivalOriginal(subject: authority.subject, recordID: record.recordId)
          result = try BackendAGSCodec.arrivalSettingsEntry(record, versionId: UUID().uuidString.lowercased(),
            parents: Array(Set([accepted.versionId] + (prior.map { [$0.entry.versionId] } ?? []))).sorted(),
            deviceId: authority.deviceId, keyEpoch: context.shared.capabilities.unlock.brainEpoch,
            at: record.fields.values.map(\.changedAt).max() ?? accepted.modifiedAt)
        }
        try await settings.arrivalAcceptMetadata(entry: result, material: material, projection: projection, authority: authority)
      } else {
        guard let path = record.files.first else { throw BackendArrivalAISettings.Failure.invalidRecord }
        let reservation = try await files.reserveArrivalOwner(sourceId: record.recordId, entry: nil, lifetime: authority.lifetime)
        do {
          let file = try RangeFile(URL(fileURLWithPath: paths.project(path)))
          result = try await settings.arrivalSettingsEntry(record, diskSHA256: record.rawSha256,
            material: material, authority: authority, keyEpoch: context.shared.capabilities.unlock.brainEpoch,
            at: record.fields.values.map(\.changedAt).max() ?? 0, projection: projection,
            finalCommit: { work in
              try reservation.withCommit {
                guard file.length == record.rawBytes, try file.digest() == record.rawSha256 else { throw CloudFailure.versionChanged }
                try BackendAGSStore.withReservedSettingsWriter(work)
              }
            })
          await reservation.release()
        } catch { await reservation.release(); throw error }
      }
      let bytes = try CloudWire.canonical(result.payload)
      let original = try await content.retain(entry: result, read: { offset, maximum in
        try RangeFile.range(bytes, offset: offset, maximum: maximum)
      })
      try await content.registerAuthored(entry: result, original: original)
      try await check()
      return result
    }
    func additionalSettings() async throws -> BackendArrivalAISettings.Inventory {
      try enter(); defer { leave() }
      try await check()
      let cut = try await profiles.arrivalRoots()
      let projects = paths.anchors.compactMap { anchor -> BackendCloudBrainProjectRoot? in
        guard anchor.identity.anchor == .project, let project = anchor.identity.projectId,
          let root = anchor.identity.rootId else { return nil }
        return .init(projectId: project, rootId: root, path: URL(fileURLWithPath: anchor.localPath))
      }
      // B5 already enumerates provider settings/assets. This contribution adds
      // project MCP documents once, and checks exhaustive evidence rather than
      // interpreting a missing default or inactive home as complete zero.
      let inventory = try BackendArrivalAIProfileRoots.inventory(cut: cut, projects: projects, paths: paths,
        declarations: { _, _ in [] })
      guard inventory.complete else { throw BackendArrivalAISettings.Failure.incompleteInventory }
      var additional: [BackendArrivalAISettings.Source] = []
      let authority = self.authority
      for source in inventory.settings.sources {
        let target = URL(fileURLWithPath: try paths.project(source.file))
        let dataRoot = context.dataRoot
        let binding = BackendArrivalB1FileAuthority.Binding(roots: [target], exclusion: cut.exclusion,
          additionalExclusions: [settings.arrivalSettingsExclusion], account: authority.lifetime, check: {
            try cut.check(); try authority.checkSynchronous()
            guard try NativeArrivalB1Files.currentChoices(dataRoot).isOn(.instructionFiles) else {
              throw BackendArrivalAISettings.Failure.localCopySuppressed
            }
          })
        try files.registerArrivalOwner(sourceId: source.id, binding: binding)
        if target.lastPathComponent == ".mcp.json" || source.profileId == "default" {
          var declared: [BackendArrivalAISettings.Binding] = []
          try files.withCapture(sourceId: source.id) { declared = try declarations(source, target) }
          additional.append(.init(id: source.id, provider: source.provider, profileId: source.profileId, scope: source.scope,
            file: source.file, format: source.format, role: source.role, beforeSession: source.beforeSession,
            executable: source.executable, declarations: declared))
        }
      }
      try cut.check(); try await check()
      return .init(sources: additional, complete: true)
    }

    func captureAsset(_ source: BackendArrivalAISettings.Source) async throws -> BackendArrivalAISettings.Asset {
      try enter(); defer { leave() }
      try await check()
      guard source.format == .asset, source.role == .asset else { throw Unavailable.invalidAsset }
      let reservation = try await files.reserveArrivalOwner(sourceId: source.id, entry: nil, lifetime: authority.lifetime)
      do {
        let file = try RangeFile(URL(fileURLWithPath: paths.project(source.file)))
        let material = try await secrets.seal(byteCount: file.length, read: { try file.read(offset: $0, maximum: $1) })
        try reservation.withCommit {
          try authority.withAttachmentMutation(under: authority.lifetime) {
            try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount { try file.check() }
          }
        }
        await reservation.release()
        try await check()
        return .init(secretRef: material.reference, rawBytes: material.rawBytes, rawSha256: material.rawSha256)
      } catch { await reservation.release(); throw error }
    }

    func read(_ entry: ArrivalEntry, offset: Int64, maximum: Int) async throws -> Data {
      try enter(); defer { leave() }
      try await check()
      if entry.kind == "ai-settings" {
        _ = try BackendAGSCodec.arrivalSettingsRecord(entry)
        let bytes = try CloudWire.canonical(entry.payload)
        let original = try await content.retain(entry: entry, read: { try RangeFile.range(bytes, offset: $0, maximum: $1) })
        return try await content.read(original, offset: offset, maximumBytes: maximum)
      }
      // Raw chat/program sources register their originals with this SAME G05
      // owner. A descriptor is not made from a pathname or a process cache.
      return try await content.read(.init(sourceId: entry.recordId, originalId: entry.versionId,
        rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256,
        storageClass: entry.storageClass, keyEpoch: entry.keyEpoch), offset: offset, maximumBytes: maximum)
    }
    func begin(_ entry: ArrivalEntry) async throws {
      try enter(); defer { leave() }
      try await check(); try entry.validate()
      guard stages[entry.recordId] == nil, starting.insert(entry.recordId).inserted else { throw BackendArrivalW4AI.Failure.busy }
      defer { starting.remove(entry.recordId) }
      let handle = try await stage.begin(.init(sourceId: entry.recordId, originalId: entry.versionId,
        rawBytes: entry.rawBytes.value, rawSha256: entry.rawSha256,
        storageClass: entry.storageClass, keyEpoch: entry.keyEpoch))
      do {
        try await check()
        guard stages[entry.recordId] == nil else { throw BackendArrivalW4AI.Failure.busy }
        stages[entry.recordId] = (entry, handle)
      } catch { try await stage.abandon(stageId: handle); throw error }
    }
    func write(_ entry: ArrivalEntry, offset: Int64, bytes: Data) async throws {
      try enter(); defer { leave() }
      try await check()
      guard let pending = stages[entry.recordId], pending.entry == entry else { throw Unavailable.changed }
      try await stage.accept(stageId: pending.handle, offset: offset, bytes: bytes)
      try await check()
    }
    func verify(_ entry: ArrivalEntry) async throws {
      try enter(); defer { leave() }
      try await check()
      guard let pending = stages[entry.recordId], pending.entry == entry else { throw Unavailable.changed }
      let original = try await stage.finish(stageId: pending.handle)
      guard original.originalId == entry.versionId, original.rawBytes == entry.rawBytes.value,
        original.rawSha256 == entry.rawSha256, original.storageClass == entry.storageClass,
        original.keyEpoch == entry.keyEpoch else { throw CloudFailure.checksumMismatch }
      let stage = self.stage
      let retained = try await content.retain(entry: entry, read: { offset, maximum in
        try await stage.read(stageId: pending.handle, offset: offset, maximumBytes: maximum)
      })
      try await content.registerAuthored(entry: entry, original: retained)
      try await check()
      if entry.kind == "ai-settings" { _ = try BackendAGSCodec.arrivalSettingsRecord(entry); verified[entry.recordId] = entry }
      try await stage.abandon(stageId: pending.handle)
      stages[entry.recordId] = nil
    }
    func abandon(_ entry: ArrivalEntry) async throws {
      try enter(); defer { leave() }
      guard let pending = stages[entry.recordId], pending.entry == entry else { return }
      try await stage.abandon(stageId: pending.handle)
      if stages[entry.recordId]?.handle == pending.handle { stages[entry.recordId] = nil }
    }
    func stop() async {
      if let stopTask { await stopTask.value; return }
      stopped = true
      let task = Task { await self.finishStop() }
      stopTask = task
      await task.value
    }
    private func finishStop() async {
      await operations.closeAndDrain()
      let own = Array(stages.values); stages = [:]; verified = [:]
      for pending in own {
        do { try await stage.abandon(stageId: pending.handle) }
        catch {
          let context = context
          await MainActor.run { context.owners?.production.report("AI setup staging cleanup could not be completed.") }
        }
      }
      // Never drain the shared stage/content owner: other attachments use it.
    }

    func acceptedEntry(_ record: BackendArrivalAISettings.Record) throws -> ArrivalEntry {
      guard let entry = verified[record.recordId], try BackendAGSCodec.arrivalSettingsRecord(entry) == record else {
        throw BackendArrivalW4AI.Failure.notReady
      }
      return entry
    }

    func readAsset(_ placement: BackendArrivalAISettings.AssetPlacement) async throws -> BackendArrivalAISettings.AssetReadBack {
      try enter(); defer { leave() }
      try await check()
      try BackendArrivalAISettings.validate(placement.record)
      guard placement.record.files.count == 1, let path = placement.record.files.first,
        try paths.project(path) == placement.destination else { throw Unavailable.invalidAsset }
      let file = try RangeFile(URL(fileURLWithPath: placement.destination))
      let digest = try file.digest()
      try file.check(); try await check()
      return .init(rawBytes: file.length, rawSha256: digest, mode: file.mode)
    }
    func placeAsset(_ placement: BackendArrivalAISettings.AssetPlacement) async throws -> BackendArrivalAISettings.AssetReadBack {
      try enter(); defer { leave() }
      try await check()
      try BackendArrivalAISettings.validate(placement.record)
      guard placement.record.format == .asset, placement.record.files.count == 1,
        placement.mode == (placement.record.executable ? 0o700 : 0o600), let path = placement.record.files.first,
        try paths.project(path) == placement.destination,
        let entry = verified[placement.record.recordId], try BackendAGSCodec.arrivalSettingsRecord(entry) == placement.record else {
        throw Unavailable.invalidAsset
      }
      let material = try await secrets.material(reference: placement.secretRef)
      guard material.rawBytes == placement.record.rawBytes, material.rawSha256 == placement.record.rawSha256 else {
        throw CloudFailure.checksumMismatch
      }
      guard placement.mode == (placement.record.executable ? 0o700 : 0o600),
        placement.record.files.count == 1 else {
        throw Unavailable.invalidAsset
      }
      let reservation = try await files.reserveArrivalOwner(sourceId: placement.record.recordId,
        entry: entry, lifetime: authority.lifetime)
      do {
        let target = URL(fileURLWithPath: placement.destination)
        let prepared = try AssetWriter(target: target, mode: placement.mode)
        var offset: Int64 = 0
        while offset < material.rawBytes {
          try await check()
          let bytes = try await secrets.read(material, offset: offset, maximumBytes: 64 * 1024)
          guard !bytes.isEmpty, Int64(bytes.count) <= material.rawBytes - offset else { throw CloudFailure.checksumMismatch }
          try prepared.append(bytes); offset += Int64(bytes.count)
        }
        try prepared.finish(length: material.rawBytes, sha256: material.rawSha256)
        let original = try BackendArrivalAISettings.OwnedOriginal(record: placement.record,
          entry: try acceptedEntry(placement.record), diskSHA256: material.rawSha256)
        try await settings.arrivalPrepareAsset(original, expectedSHA256: placement.expectedRevision, authority: authority,
          finalCommit: { work in try reservation.withCommit { try BackendAGSStore.withReservedSettingsWriter(work) } })
        var materials: [String: BackendArrivalKeys.Sealed] = [:]
        for reference in placement.record.secretRefs { materials[reference] = try await secrets.material(reference: reference) }
        // Root/session/host/marks/choice/original are rechecked by G02, then
        // both attachments fence physical publication and AGS bookkeeping.
        try await settings.arrivalCommitAsset(original, material: materials, authority: authority,
          withCommit: { work in try reservation.withCommit { try BackendAGSStore.withReservedSettingsWriter(work) } }, publish: {
            try prepared.publish(expected: placement.expectedRevision)
            let actual = try RangeFile(target)
            return .init(rawBytes: actual.length, rawSha256: try actual.digest(), mode: actual.mode)
          })
        let actual = try RangeFile(target)
        let result = BackendArrivalAISettings.AssetReadBack(rawBytes: actual.length, rawSha256: try actual.digest(), mode: actual.mode)
        await reservation.release()
        try await check()
        return result
      } catch { await reservation.release(); throw error }
    }
  }

  /// Attachment task accounting only; file ownership still comes from G02.
  /// The lock protects a counter and continuations and never crosses an await.
  final class OperationDrain: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var closed = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func enter() throws {
      try lock.withLock {
        guard !closed else { throw CancellationError() }
        count += 1
      }
    }
    func leave() {
      let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
        count -= 1
        guard count == 0 else { return [] }
        let ready = waiters; waiters = []; return ready
      }
      for continuation in ready { continuation.resume() }
    }
    func closeAndDrain() async {
      await withCheckedContinuation { continuation in
        let complete = lock.withLock {
          closed = true
          if count == 0 { return true }
          waiters.append(continuation); return false
        }
        if complete { continuation.resume() }
      }
    }
  }

  /// An open no-follow descriptor pins the real bytes across bounded range
  /// reads. Independent SHA256 and inode/ctime/length readback detect changes;
  /// a successful incoming hash is never simply echoed.
  final class RangeFile: @unchecked Sendable {
    private let fd: Int32
    private let parent: Directory
    let url: URL
    let length: Int64
    let mode: UInt16
    private let before: stat
    init(_ url: URL) throws {
      self.url = url
      parent = try Directory(url.deletingLastPathComponent())
      fd = openat(parent.fd, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { throw Unavailable.invalidAsset }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
        Darwin.close(fd); throw Unavailable.invalidAsset
      }
      before = info; length = info.st_size; mode = UInt16(info.st_mode & 0o777)
    }
    deinit { Darwin.close(fd) }
    func check() throws {
      try parent.check()
      var open = stat(), path = stat()
      guard fstat(fd, &open) == 0, fstatat(parent.fd, url.lastPathComponent, &path, AT_SYMLINK_NOFOLLOW) == 0,
        path.st_mode & S_IFMT == S_IFREG, open.st_ino == before.st_ino, path.st_ino == before.st_ino,
        open.st_dev == before.st_dev, path.st_dev == before.st_dev,
        open.st_size == before.st_size, open.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
        open.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
        open.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
        open.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else { throw Unavailable.changed }
    }
    func read(offset: Int64, maximum: Int) throws -> Data {
      guard offset >= 0, offset <= length, maximum > 0 else { throw Unavailable.invalidAsset }
      try check()
      let count = Int(min(Int64(maximum), length - offset))
      var result = Data(count: count)
      var done = 0
      while done < count {
        try Task.checkCancellation()
        let read = result.withUnsafeMutableBytes { Darwin.pread(fd, $0.baseAddress?.advanced(by: done), count - done, offset + Int64(done)) }
        if read < 0, errno == EINTR { continue }
        guard read > 0 else { throw Unavailable.changed }; done += read
      }
      try check(); return result
    }
    func digest() throws -> String {
      var hash = SHA256(), offset: Int64 = 0
      while offset < length {
        let bytes = try read(offset: offset, maximum: 64 * 1024)
        hash.update(data: bytes); offset += Int64(bytes.count)
      }
      try check()
      return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    static func range(_ bytes: Data, offset: Int64, maximum: Int) throws -> Data {
      guard offset >= 0, offset <= Int64(bytes.count), maximum > 0 else { throw Unavailable.invalidAsset }
      let start = Int(offset), count = min(maximum, bytes.count - start)
      return bytes.subdata(in: start..<(start + count))
    }
  }

  private final class Directory: @unchecked Sendable {
    let fd: Int32
    private let url: URL
    private let device: dev_t
    private let inode: ino_t
    init(_ url: URL) throws {
      self.url = url
      fd = try Self.open(url)
      var info = stat()
      guard fstat(fd, &info) == 0 else { Darwin.close(fd); throw Unavailable.invalidAsset }
      device = info.st_dev; inode = info.st_ino
    }
    deinit { Darwin.close(fd) }
    func check() throws {
      let current = try Self.open(url)
      defer { Darwin.close(current) }
      var info = stat()
      guard fstat(current, &info) == 0, info.st_dev == device, info.st_ino == inode else { throw Unavailable.changed }
    }
    private static func open(_ url: URL) throws -> Int32 {
      let path = ArrivalNativeSystemPath.path(url.standardizedFileURL.path)
      guard path.hasPrefix("/"), !path.contains("\0") else { throw Unavailable.invalidAsset }
      var current = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard current >= 0 else { throw Unavailable.invalidAsset }
      do {
        for component in path.split(separator: "/") {
          let next = openat(current, String(component), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard next >= 0 else { throw Unavailable.invalidAsset }
          Darwin.close(current); current = next
        }
        return current
      } catch { Darwin.close(current); throw error }
    }
  }

  private final class AssetWriter: @unchecked Sendable {
    let target: URL
    let temporary: URL
    private let fd: Int32
    private let mode: UInt16
    private let parent: Directory
    init(target: URL, mode: UInt16) throws {
      guard mode == 0o600 || mode == 0o700 else { throw Unavailable.invalidAsset }
      self.target = target; self.mode = mode
      // A retained descriptor, checked again at publication, excludes symlink
      // ancestors and a directory moved while streaming awaited secret ranges.
      parent = try Directory(target.deletingLastPathComponent())
      temporary = target.deletingLastPathComponent().appendingPathComponent(".ags-asset-" + UUID().uuidString.lowercased())
      fd = openat(parent.fd, temporary.lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(mode))
      guard fd >= 0 else { throw Unavailable.invalidAsset }
    }
    deinit { Darwin.close(fd); unlinkat(parent.fd, temporary.lastPathComponent, 0) }
    func append(_ bytes: Data) throws {
      try bytes.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
          let count = Darwin.write(fd, raw.baseAddress?.advanced(by: offset), raw.count - offset)
          if count < 0, errno == EINTR { continue }
          guard count > 0 else { throw Unavailable.invalidAsset }; offset += count
        }
      }
    }
    func finish(length: Int64, sha256: String) throws {
      guard fchmod(fd, mode_t(mode)) == 0, fsync(fd) == 0 else { throw Unavailable.invalidAsset }
      let actual = try RangeFile(temporary)
      guard actual.length == length, try actual.digest() == sha256 else { throw CloudFailure.checksumMismatch }
    }
    func publish(expected: String?) throws {
      try parent.check()
      var info = stat()
      if fstatat(parent.fd, target.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 {
        let current = try RangeFile(target)
        guard let expected, try current.digest() == expected else { throw CloudFailure.versionChanged }
        // Loser metadata/material must already be retained in the real AGS
        // custody before replacing physical bytes; caller validates that cut.
      } else if errno != ENOENT || expected != nil { throw CloudFailure.versionChanged }
      try parent.check()
      guard renameat(parent.fd, temporary.lastPathComponent, parent.fd, target.lastPathComponent) == 0,
        fsync(parent.fd) == 0 else { throw Unavailable.invalidAsset }
      try parent.check()
    }
  }
}
