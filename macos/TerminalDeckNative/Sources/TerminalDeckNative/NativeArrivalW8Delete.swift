import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

@objc(TDArrivalW8DeleteFactory)
@MainActor
final class NativeArrivalW8DeleteFactory: NSObject, NativeArrivalDeleteFactory {
  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalComposition.Attachment {
    try await context.shared.check()
    guard context.shared.capabilities.enabled, context.shared.capabilities.storageEntitled,
      context.owners != nil else { return .init(id: "w8") }
    let accountOwners = try await NativeArrivalB1Files.accountOwners(context)
    let shared = context.shared
    let coordinator = BackendArrivalW8Delete(subject: shared.subject, deviceId: shared.device.deviceId, lifetime: shared.lifetime,
      ports: .init(check: { try await shared.check() },
        syncEnabled: { kind in
          guard let choice = choice(for: kind) else { return true }
          return NativeCloudSyncChoices.isOn(choice, dataRoot: context.dataRoot)
        }, mark: { entry, lease in
          switch entry.kind {
          case "memory":
            guard entry.payloadType == "td-arrival-owned-record-1",
              let record = entry.payload.raw["legacyOperation"]["source"]["recordId"].string,
              record.hasPrefix("file/") else { return nil }
            guard let store = await NativeCloudFileOps.store() else { throw ArrivalFailure.unavailable }
            return try await store.arrivalW8Mark(path: String(record.dropFirst(5)), lease: lease)
          case "seats", "agents":
            guard let owner = accountOwners.records?.agents else { throw ArrivalFailure.unavailable }
            return try await owner.arrivalW8Mark(entry, lease: lease)
          case "tasks":
            guard let owner = accountOwners.kinds?.tasks else { throw ArrivalFailure.unavailable }
            return try await owner.arrivalW8Mark(entry, lease: lease)
          default: return nil
          }
        }, target: { entry in try BackendArrivalW8Delete.recordTarget(entry) },
        owners: { try await baseOwners(context) },
        manuals: { try await shared.engine.routes.manualAccess() },
        history: { projectId, generation in
          try await shared.check()
          let answer = try await shared.transport.readIndex(scope: projectId == nil ? "account" : "project",
            projectId: projectId, generation: generation)
          try await shared.check()
          let verified = try await shared.engine.receiver.readIndex(answer, projectId: projectId)
          try await shared.check()
          return try .init(answer: answer, verified: verified)
        }, publish: { entries, intent in
          try await shared.check()
          let published = try await shared.engine.publish(entries, deleteIntent: intent)
          try await shared.check()
          return published
        }, sourceChanged: { await shared.engine.sourceChanged($0) }, macName: { id in await NativeCloudDeleteNames.macName(id) ?? "another device" },
        mutationAllowed: { entry in
          if entry.kind == "memory", entry.payload.raw["row"].string == CloudSyncChoices.accountMarksRow { return true }
          guard let choice = choice(for: entry.kind) else { return true }
          return NativeCloudSyncChoices.isOn(choice, dataRoot: context.dataRoot)
        }))
    return attachment(coordinator: coordinator, manual: NativeArrivalB9Keepers.manual(context, owners: accountOwners, lease: coordinator.lease))
  }

  /// The real factory and synthetic tests use the same lifecycle and presentation adapter.
  static func attachment(coordinator: BackendArrivalW8Delete,
    presentation: NativeArrivalWavePresentation = .shared,
    manual: BackendArrivalComposition.ManualAccess? = nil) -> BackendArrivalComposition.Attachment {
    let binding = NativeArrivalW8DeleteBinding(coordinator: coordinator, presentation: presentation)
    return .init(id: "w8", disposition: { try await coordinator.disposition($0) },
      removal: { try await coordinator.remove($0) },
      start: {
        try await coordinator.start()
        try await binding.attach()
      },
      event: { _ in try await coordinator.flushPending() },
      catalog: { index, _ in
        if let publication = index.publication {
          try await coordinator.catalog(index, publication: publication)
        } else { throw BackendArrivalW8Delete.Failure.unavailable }
      },
      manual: manual,
      stop: {
        await coordinator.stop()
        await binding.detach()
      })
  }

  /// Existing switches only. A kind without a released switch has the released all-on default;
  /// W8 adds no preference, and an opt-out never mutates the account catalog.
  nonisolated static func choice(for kind: String) -> CloudSyncKind? {
    switch kind {
    case "memory": .memory
    case "projects": .projects
    case "seats", "agents": .agents
    case "tasks": .tasks
    case "settings": .settings
    case "rules", "project-folders", "ai-settings": .instructionFiles
    case "cloud-folder": .cloudFolder
    case "artifacts": .artifacts
    case "keys", "browser-logins": .secrets
    case "code": .codeBackup
    case "app-chat", "provider-chat", "chats", "app-chats": .sessions
    default: nil
    }
  }

  @MainActor private static func baseOwners(_ context: NativeArrivalWaveContext) async throws -> [String: any CloudDeleteOwning] {
    try await context.shared.check()
    var owners: [String: any CloudDeleteOwning] = [:]
    // This account's real graph, never a newly opened or process-global replacement.
    let actual = try await NativeArrivalB1Files.accountOwners(context)
    if let store = await NativeCloudFileOps.store() { owners["memory"] = store }
    if let folder = actual.cloudFolder { owners["cloudFolder"] = folder }
    if let artifacts = actual.artifacts { owners["artifacts"] = artifacts }
    if let boot = actual.boot { owners["boot"] = boot }
    if let tasks = actual.kinds?.tasks { owners["task"] = tasks }
    if let agents = actual.records?.agents { owners["agent"] = agents }
    if let projects = actual.records?.projects { owners["project"] = projects }
    try await context.shared.check()
    return owners
  }
}

/// A token belongs to one presentation object and account attachment. An old account's stop may
/// never erase the hooks installed by a newer account, even if their async teardown overlaps.
@MainActor
final class NativeArrivalW8DeleteBinding {
  private static var owners: [ObjectIdentifier: UUID] = [:]
  private let token = UUID()
  private let coordinator: BackendArrivalW8Delete
  private let presentation: NativeArrivalWavePresentation
  private var attached = false
  init(coordinator: BackendArrivalW8Delete, presentation: NativeArrivalWavePresentation) {
    self.coordinator = coordinator; self.presentation = presentation
  }
  func attach() throws {
    try coordinator.lease.check()
    try coordinator.lease.withMutation {
      let key = ObjectIdentifier(presentation)
      Self.owners[key] = token
      attached = true
      let coordinator = coordinator
      let checkBinding: @MainActor () throws -> Void = { [weak self] in
        guard let self, self.attached, Self.owners[key] == self.token else { throw CancellationError() }
        try coordinator.lease.check()
      }
      presentation.contents = { model, handles, allowBin in
        // The manual providers may include Bin rows. A tool/fresh-model read cannot even ask them.
        guard allowBin else { return (model, handles) }
        try checkBinding()
        let rows = try await coordinator.contents(allowBin: true)
        try checkBinding()
        var made = model
        let replacements = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        guard model.items.allSatisfy({ old in replacements[old.id].map { $0.kind == old.kind } ?? true }) else {
          throw BackendArrivalW8Delete.Failure.ambiguousOwner
        }
        made.items.removeAll { replacements[$0.id] != nil }
        made.items += rows
        for kind in Set(rows.map(\.kind)) {
          made.counts[kind] = made.items.filter { $0.kind == kind && !BackendCloudNoteIdentity.isBin($0.state) }
            .reduce(0) { $0 + ($1.entries ?? 1) }
        }
        return (made, handles)
      }
      presentation.open = { item, version, allowBin in
        guard allowBin else { return nil }
        try checkBinding()
        guard let data = try await coordinator.open(item.id, version: version, allowBin: true) else { return nil }
        try checkBinding()
        return NativeCloudOpened(itemId: item.id, versionId: version, text: String(data: data, encoding: .utf8))
      }
      presentation.useVersion = { item, version, allowBin in
        guard allowBin else { return false }
        try checkBinding()
        let used = try await coordinator.useVersion(item, version: version, allowBin: allowBin)
        try checkBinding()
        return used
      }
      // The existing delete door calls only its live methods on a tool request. No tools contribution
      // receives a manual access value or a retained-generation reader.
      presentation.deleteOwners = {
        // A failed owner read must reach the existing page/tool error path, never look like an empty Bin.
        do {
          try checkBinding()
          let owners = try await coordinator.routedOwners()
          try checkBinding()
          return owners
        }
        catch { return ["arrival-unavailable": BackendArrivalW8Delete.UnavailableOwner()] }
      }
      presentation.deleteTargets = {
        try checkBinding()
        let targets = try await coordinator.deleteTargets()
        try checkBinding()
        return targets
      }
    }
  }
  func detach() {
    guard attached else { return }
    attached = false
    let key = ObjectIdentifier(presentation)
    guard Self.owners[key] == token else { return }
    Self.owners[key] = nil
    presentation.contents = { model, handles, _ in (model, handles) }
    presentation.open = { _, _, _ in nil }
    presentation.useVersion = { _, _, _ in false }
    presentation.deleteOwners = { [:] }
    presentation.deleteTargets = { [] }
  }
}
