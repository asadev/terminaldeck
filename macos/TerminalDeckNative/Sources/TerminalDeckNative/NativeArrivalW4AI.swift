import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The root hands over its ACTUAL owners here. The frozen root has no complete
/// AI writer/installer/reader bundle; absence is a visible unavailable failure for
/// an enabled account, never a ready barrier or a replacement store.
@MainActor
enum NativeArrivalW4AI {
  typealias Bind = @MainActor @Sendable (NativeArrivalWaveContext, BackendArrivalW4AI.Authority)
    async throws -> BackendArrivalW4AI.Owners
  static var bindOwners: Bind?

  static func admitted(enabled: Bool, entitled: Bool, hasOwners: Bool,
    make: @MainActor () async throws -> BackendArrivalComposition.Attachment) async throws -> BackendArrivalComposition.Attachment {
    guard enabled, entitled, hasOwners else { return .init(id: "w4") }
    return try await make()
  }

  static func make(_ context: NativeArrivalWaveContext, bind: Bind?) async throws -> BackendArrivalComposition.Attachment {
    let shared = context.shared
    return try await admitted(enabled: shared.capabilities.enabled, entitled: shared.capabilities.storageEntitled,
      hasOwners: context.owners != nil) { try await makeActive(context, bind: bind) }
  }

  static func sessionCut(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalB6SessionRows.Cut {
    try await context.shared.check()
    guard let production = context.owners?.production, let sessions = production.sessions,
      let chats = production.sessionChats else { throw BackendArrivalB6Unavailable.completeSessionArchive }
    let service = try NativeCloudChats.shared.arrivalSessionCut()
    let names = NativeSessionNames.shared.names
    let cut = try await sessions.arrivalSessionRows(chats: chats, cloud: service.rows, names: names,
      serviceAliases: service.serviceAliases)
    try await context.shared.check()
    guard names == NativeSessionNames.shared.names, service == (try NativeCloudChats.shared.arrivalSessionCut()) else {
      throw BackendArrivalChats.Failure.changedSource
    }
    return try cut.validated()
  }

  private static func bindSiblingOffers(_ context: NativeArrivalWaveContext, id: UUID,
    sessions: BackendCompositionSessions, authority: BackendArrivalW4AI.Authority) async throws {
    try await authority.check()
    try await context.shared.check()
    if let actions = await BackendCodeBackupHolder.shared.actions {
      let code = await actions.arrivalB2RetainedOwners()
      try await context.shared.check()
      try await authority.check()
      try await sessions.bindArrivalSiblingOffers(.init(id: id, subject: context.shared.subject,
        directory: context.shared.directory.appendingPathComponent("session-offers", isDirectory: true),
        lifetime: context.shared.lifetime, code: code.ledger, authority: authority))
    } else {
      await sessions.clearArrivalSiblingOffers(id: id)
    }
  }

  private static func makeActive(_ context: NativeArrivalWaveContext, bind: Bind?) async throws -> BackendArrivalComposition.Attachment {
    let shared = context.shared
    try await shared.check()
    guard let bind, let sessions = context.owners?.production.sessions else {
      throw BackendArrivalW4AI.Failure.ownerBindingUnavailable
    }
    let authority = BackendArrivalW4AI.Authority(subject: shared.subject, deviceId: shared.device.deviceId,
      lifetime: shared.lifetime, check: { try await shared.check() })
    let owners = try await bind(context, authority)
    try await authority.check()
    let presentation = NativeArrivalW4AIPresentation(report: { message in context.owners?.production.report(message) })
    #if arch(arm64)
    let platform = "macos-arm64"
    #else
    let platform = "macos-x86_64"
    #endif
    let binding = UUID()
    let runtime = try BackendArrivalW4AI.Runtime(authority: authority, platform: platform,
      toolsRoot: context.dataRoot.appendingPathComponent("tools", isDirectory: true),
      brainEpoch: shared.capabilities.unlock.brainEpoch, owners: owners,
      sourceChanged: { await shared.engine.sourceChanged($0) },
      changed: { snapshot in
        do {
          let cut = try await sessionCut(context)
          guard cut.rows == snapshot.rows else { throw BackendArrivalChats.Failure.changedSource }
          await presentation.update(snapshot, lifetime: shared.lifetime, cut: cut)
        } catch {
          await presentation.projectionFailed()
        }
      })
    do {
      try await authority.check()
      await sessions.bindArrivalRows(id: binding) { input in
        try await authority.check()
        let snapshot = await runtime.snapshot()
        let cut = try await sessionCut(context)
        guard cut.rows == snapshot.rows else { throw BackendArrivalChats.Failure.changedSource }
        let result = try NativeArrivalW4AIRows.rpc(input, cut: cut)
        try await authority.check()
        return result
      }
      try await authority.check()
      presentation.attach()
      return runtime.attachment(perform: { action, rpc in
        try await shared.engine.routes.perform(action, context: rpc)
      }, detach: {
        await sessions.clearArrivalRows(id: binding)
        await sessions.clearArrivalSiblingOffers(id: binding)
        await presentation.detach()
      })
    } catch {
      await runtime.stop()
      await sessions.clearArrivalRows(id: binding)
      await sessions.clearArrivalSiblingOffers(id: binding)
      presentation.detach()
      throw error
    }
  }
}

@MainActor
@objc(TDArrivalW4AIFactory)
final class NativeArrivalW4AIFactory: NSObject, NativeArrivalAIFactory {
  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalComposition.Attachment {
    try await NativeArrivalW4AI.make(context, bind: NativeArrivalW4AI.bindOwners)
  }
}

/// Only this account's binding can update or remove these hooks. An older stop
/// arriving after the next account attached must not blank its names or sign-ins.
@MainActor
final class NativeArrivalW4AIPresentation {
  private static var current: UUID?
  private let id = UUID()
  private var rows: [BackendArrivalAppChats.SessionRow] = []
  private var cut: BackendArrivalB6SessionRows.Cut?
  private var lifetime: CloudArrivalWriteLifetime?
  private var signIns: [NativeArrivalStore.SignIn] = []
  private let report: @MainActor (String) -> Void
  private(set) var problem: BackendArrivalW4AI.Failure?

  init(report: @escaping @MainActor (String) -> Void) { self.report = report }

  func attach() {
    Self.current = id
    NativeArrivalWavePresentation.shared.signIns = { [weak self] in
      guard let self, Self.current == self.id, self.lifetime?.isActive == true else { return [] }
      return self.signIns
    }
    NativeArrivalWavePresentation.shared.accountSessionRows = { [weak self] input, others in
      guard let self else { return input }
      guard Self.current == self.id, self.lifetime?.isActive == true, let cut = self.cut else { return input }
      do { return try NativeArrivalW4AIRows.cloud(input, cut: cut, othersOnly: others) }
      catch {
        // The synchronous existing hook cannot throw. Preserve its real rows;
        // an invalid registry projection is recorded and never becomes an empty list.
        if self.problem != .invalidEntry { self.report("Cloud session rows could not be projected.") }
        self.problem = .invalidEntry
        return input
      }
    }
  }

  func projectionFailed() {
    guard Self.current == id else { return }
    cut = nil
    if problem != .invalidEntry { report("Cloud session rows could not be projected.") }
    problem = .invalidEntry
  }

  func update(_ snapshot: BackendArrivalW4AI.Snapshot, lifetime: CloudArrivalWriteLifetime,
    cut: BackendArrivalB6SessionRows.Cut? = nil) {
    guard Self.current == id else { return }
    do { try lifetime.check() }
    catch { problem = .staleCatalog; self.cut = nil; return }
    rows = snapshot.rows
    self.cut = cut ?? .init(rows: snapshot.rows, aliases: [:])
    self.lifetime = lifetime
    problem = nil
    var seen = Set<String>()
    signIns = snapshot.signIns.rows.compactMap { row in
      guard seen.insert(row.provider).inserted else { return nil }
      let name: String
      switch row.provider {
      case "claude": name = "Claude"
      case "codex": name = "Codex"
      case "gemini": name = "Gemini"
      default: name = row.provider
      }
      return .init(provider: row.provider, name: name)
    }
  }

  func detach() {
    guard Self.current == id else { return }
    Self.current = nil
    rows = []
    cut = nil
    lifetime = nil
    signIns = []
    NativeArrivalWavePresentation.shared.signIns = { [] }
    NativeArrivalWavePresentation.shared.accountSessionRows = { rows, _ in rows }
  }
}

/// Display projections only. Neither function mutates the executable PTY/host
/// catalogue. Existing process/move/status metadata survives identity/name/type
/// projection; newly observed rows absent from an older cut are never dropped.
enum NativeArrivalW4AIRows {
  static func rpc(_ input: [NativeRPCValue], authoritative rows: [BackendArrivalAppChats.SessionRow]) throws -> [NativeRPCValue] {
    try rpc(input, cut: .init(rows: rows, aliases: [:]), legacyRetainedRows: true)
  }

  static func rpc(_ input: [NativeRPCValue], cut: BackendArrivalB6SessionRows.Cut,
    legacyRetainedRows: Bool = false) throws -> [NativeRPCValue] {
    let cut = try cut.validated()
    var byStable: [String: NativeRPCValue] = [:]
    var incoming: [String] = []
    for value in input {
      guard value.fields != nil, let id = value["id"].string, !id.isEmpty else {
        throw BackendArrivalW4AI.Failure.invalidEntry
      }
      let stable = cut.aliases[id] ?? id
      // A process may advertise its tab, but it cannot override the owner's alias cut.
      if !legacyRetainedRows, let tab = value["tabKey"].string, !tab.isEmpty, tab != stable {
        throw BackendArrivalChats.Failure.changedSource
      }
      guard byStable[stable] == nil else { throw BackendArrivalW4AI.Failure.invalidEntry }
      byStable[stable] = value
      incoming.append(stable)
    }
    let projected: [NativeRPCValue] = cut.rows.compactMap { row in
      // RPC consumers treat a missing exit code as a live process. Retained-only rows belong
      // to the account projection below; do not fabricate runnable session metadata for them.
      let current = byStable.removeValue(forKey: row.id)
      guard let existing = current ?? (legacyRetainedRows ? .object([.init("id", .string(row.id))]) : nil) else { return nil }
      return existing.setting("name", .string(row.name)).setting("title", .string(row.name))
        .setting("kind", .string(row.type.rawValue)).setting("chat", .bool(row.type == .chat))
    }
    return projected + incoming.compactMap { byStable[$0] }
  }

  static func cloud(_ input: [BackendCloudSessionsRead.Row], authoritative rows: [BackendArrivalAppChats.SessionRow],
    othersOnly: Bool) throws -> [BackendCloudSessionsRead.Row] {
    try cloud(input, cut: .init(rows: rows, aliases: [:]), othersOnly: othersOnly)
  }

  static func cloud(_ input: [BackendCloudSessionsRead.Row], cut: BackendArrivalB6SessionRows.Cut,
    othersOnly: Bool) throws -> [BackendCloudSessionsRead.Row] {
    let cut = try cut.validated()
    var remaining = input
    var result: [BackendCloudSessionsRead.Row] = []
    var seen = Set<String>()
    for value in input {
      guard seen.insert(value.ref).inserted else { throw BackendArrivalW4AI.Failure.invalidEntry }
      if let stable = cut.serviceAliases[value.ref], value.sessionId != stable {
        throw BackendArrivalChats.Failure.changedSource
      }
    }
    for row in cut.rows {
      let indices = remaining.indices.filter {
        let value = remaining[$0]
        return cut.serviceAliases[value.ref] == row.id || value.ref == row.id || value.sessionId == row.id
      }
      // One tab can have multiple service references. Each reference keeps its real machine and
      // failed/move coverage; do not manufacture a peer or throw that evidence away by deduping ids.
      for index in indices {
        let existing = remaining[index]
        let raw = try NativeRPCValue.parseJSON(JSONEncoder().encode(existing))
          .setting("name", .string(row.name)).setting("kind", .string(row.type.rawValue))
        result.append(try JSONDecoder().decode(BackendCloudSessionsRead.Row.self, from: raw.encodedJSON()))
      }
      for index in indices.reversed() { remaining.remove(at: index) }
      if indices.isEmpty, !othersOnly {
        result.append(.init(ref: row.id, name: row.name, lastUsedAt: 0, project: nil,
          ai: row.provider?.rawValue, kind: row.type.rawValue, machineName: "", machineOn: false))
      }
    }
    return result + remaining
  }
}
