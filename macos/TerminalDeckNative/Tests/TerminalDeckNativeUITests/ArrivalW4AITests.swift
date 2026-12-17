import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend
@testable import TerminalDeckNative

/// Synthetic owners only. These declarations are written for the joint proof;
/// this lane does not execute them. No ambient provider home or Keychain is used.
@Suite(.serialized)
@MainActor
final class ArrivalW4AITests {
  private typealias AI = BackendArrivalW4AI
  private typealias Settings = BackendArrivalAISettings
  private typealias App = BackendArrivalAppChats
  private nonisolated static let subject = "60000000-0000-4000-8000-000000000001"
  private nonisolated static let device = "60000000-0000-4000-8000-000000000002"
  private nonisolated static let conversation = "60000000-0000-4000-8000-000000000003"
  private nonisolated static let sourceIds: Set<String> = ["session-chats", "hoot-chat", "drafts/delivery", "drafts/outgoing",
    "legacy-copilot", "hoot-tasks", "hoot-lasting", "native-drafts", "flow", "hoot", "knowledge", "provider-knowledge"]
  private enum Injected: Error { case unavailable, wrongBytes, noLease }

  private actor Suspension {
    private var waiter: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?
    private var began = false
    func hold() async {
      began = true
      observer?.resume()
      observer = nil
      await withCheckedContinuation { waiter = $0 }
    }
    func started() async {
      if began { return }
      await withCheckedContinuation { observer = $0 }
    }
    func release() { waiter?.resume(); waiter = nil }
  }

  /// One fake actual writer: its lease covers the final CAS and authority mutation.
  /// Blob access is synchronous because the proven chat ports stream synchronously.
  private final class Memory: @unchecked Sendable {
    struct State {
      var calls: [String] = []
      var known: [ArrivalEntry] = []
      var payloads: [String: Data] = [:]
      var secrets: [String: Data] = [:]
      var settingsSources: [Settings.Source] = []
      var settingBytes = Data("{\"model\":\"synthetic-model\",\"api_key\":\"synthetic-static-key\"}".utf8)
      var settingsRecord: Settings.Record?
      var settingsOutput = Data()
      var revision = "revision-0"
      var settingsCommits = 0
      var wrongSettingsReadback = false
      var failedKinds: Set<String> = []
      var unavailableKinds: Set<String> = []
      var mark: ArrivalLocalDisposition = .required
      var programEntries: [ArrivalEntry] = []
      var installed = false
      var badArtifact = false
      var installStarted = false
      var operation: UUID?
      var inspection: BackendArrivalProgramSignIns.Inspection = .notRequired
      var authorizedRPC: UUID?
      var providerOpened = 0
      var providerSources: [BackendArrivalChats.Source] = []
      var appSources: [App.Source] = []
      var appEnumerated: Set<String> = ArrivalW4AITests.sourceIds
      var staged: [String: Data] = [:]
      var received: [String: Data] = [:]
      var nativeOutput: [String: Data] = [:]
      var kept: Set<String> = []
      var wrongResume = false
      var activeTarget = false
      var inertTarget = false
      var wrongLinks = false
      var rows: [App.SessionRow] = []
      var whatsapp: WhatsAppAgentRecord?
      var newerWhatsAppChoice = false
      var wrongWhatsAppReadback = false
      var moveHeld = false
      var readerCount = 0
      var handoffs = 0
      var observeCount = 0
      var cancelCount = 0
      var changes: [String] = []
      var eventContinuation: AsyncStream<AI.Event>.Continuation?
      var lifecycle: [AI.Event] = []
      var scopeRevision = "grant-1"
      var changeScopeDuringApproval = false
      var manualReads = 0
      var requestedPrograms: Set<String> = ["codex"]
    }
    private let lock = NSLock()
    private var state = State()
    func read<T>(_ body: (State) throws -> T) rethrows -> T { try lock.withLock { try body(state) } }
    func read<T>(_ key: KeyPath<State, T>) -> T { lock.withLock { state[keyPath: key] } }
    @discardableResult func edit<T>(_ body: (inout State) throws -> T) rethrows -> T {
      try lock.withLock { try body(&state) }
    }
    func record(_ call: String) { edit { $0.calls.append(call) } }
    func raw(_ id: String) throws -> Data {
      try read { guard let data = $0.payloads[id] else { throw Injected.unavailable }; return data }
    }
    func remember(_ entries: [ArrivalEntry]) {
      edit { state in
        for entry in entries {
          state.known.removeAll { $0.kind == entry.kind && $0.recordId == entry.recordId }
          state.known.append(entry)
        }
      }
    }
    func storeRange(id: String, version: String, raw: BackendArrivalChats.Raw,
      offset: Int64, length: Int, hash: String) throws -> ArrivalSlice {
      let data = try raw.read(offset, length)
      guard data.count == length, CloudSyncBytes.hash(data) == hash, try raw.unchanged() else { throw Injected.wrongBytes }
      let bundle = try CloudConversationIdentity.uuid(["w4-synthetic-bundle", id, version, String(offset), hash])
      edit { $0.payloads[bundle] = data }
      return .init(bundleId: bundle, partNumber: 1, offset: .zero, length: try .init(Int64(length)), sha256: hash)
    }
    func receive(id: String) -> BackendArrivalChats.ReceivePorts {
      .init(read: { offset, maximum in
        let bytes = self.read { $0.received[id] ?? Data() }
        return try ArrivalW4AITests.portion(bytes, offset, maximum)
      }, write: { offset, data in
        try self.edit { state in
          var bytes = state.received[id] ?? Data()
          guard offset == Int64(bytes.count) else { throw Injected.wrongBytes }
          bytes.append(data)
          state.received[id] = bytes
        }
      }, fetch: { range in
        let bytes = try self.raw(range.slice.bundleId)
        return try ArrivalW4AITests.portion(bytes, range.slice.offset.value, range.length)
      })
    }
  }

  private struct Fixture: Sendable {
    let runtime: AI.Runtime
    let authority: AI.Authority
    let lifetime: CloudArrivalWriteLifetime
    let memory: Memory
    let root: URL
    let suspension: Suspension?

    func select(_ entries: [ArrivalEntry], complete: Bool = true, kinds: Set<String> = AI.sourceKinds,
      generation: String = "7") async throws {
      try await runtime.select(generation: generation, complete: complete, kinds: kinds, entries: entries)
    }
    func capture(_ kind: String) async throws -> [ArrivalEntry] {
      let project: String? = kind == "ai-settings"
        ? (memory.read { $0.settingsSources.first?.scope == .project } ? "project" : nil)
        : ["chats", "app-chats", "memory"].contains(kind) ? "project" : nil
      let snapshot = try await runtime.snapshot(projectId: project, kind: kind)
      var entries: [ArrivalEntry] = []
      for try await entry in snapshot.entries { entries.append(entry) }
      memory.remember(entries)
      return entries
    }
    func commit(_ entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
      try await runtime.stage(entry: entry)
      let bytes = try memory.raw(entry.recordId)
      if !bytes.isEmpty { try await runtime.write(entry: entry, offset: .zero, bytes: bytes) }
      return try await runtime.verifyAndCommit(entry: entry)
    }
    func remove() {
      do { try FileManager.default.removeItem(at: root) }
      catch { Issue.record("Could not remove the synthetic W4 fixture.") }
    }
  }

  private nonisolated static func portion(_ data: Data, _ offset: Int64, _ maximum: Int) throws -> Data {
    guard offset >= 0, offset <= Int64(data.count), maximum >= 0 else { throw Injected.wrongBytes }
    let start = Int(offset)
    return data.subdata(in: start..<min(data.count, start + maximum))
  }

  private nonisolated static func encodedEntry<T: Encodable>(_ value: T, kind: String, id: String,
    parents: [String] = [], projectId: String? = nil, rootId: String? = nil) throws -> (ArrivalEntry, Data) {
    let data = try CloudWire.canonical(value)
    let hash = CloudSyncBytes.hash(data)
    let entry = ArrivalEntry(kind: kind, recordId: id, projectId: projectId, rootId: rootId,
      versionId: try CloudConversationIdentity.uuid(["w4-synthetic-version", id, hash]), parents: parents,
      originDeviceId: device, modifiedAt: 10, storageClass: .brain, keyEpoch: 3, platforms: [.macos],
      payloadType: "synthetic-" + kind, payload: try CloudWire.decode(CloudValue.self, from: data),
      rawBytes: try .init(Int64(data.count)), rawSha256: hash, normalizedSha256: hash, slices: [])
    return (entry, data)
  }

  private func fixture(scope: Settings.Scope = .home, rotating: String? = nil,
    includeSettings: Bool = true, includeProgram: Bool = true, suspendWriter: Bool = false,
    suspendMove: Bool = false) async throws -> Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-w4-synthetic-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let memory = Memory(), lifetime = CloudArrivalWriteLifetime()
    let authority = AI.Authority(subject: Self.subject, deviceId: Self.device, lifetime: lifetime, check: {})
    let suspension = suspendWriter || suspendMove ? Suspension() : nil
    let home = root.appendingPathComponent("home"), deck = root.appendingPathComponent("deck")
    let project = root.appendingPathComponent("project")
    let paths = try BackendArrivalPaths(anchors: [
      .init(identity: PortablePath(anchor: .home), localPath: home.path),
      .init(identity: PortablePath(anchor: .deck), localPath: deck.path),
      .init(identity: PortablePath(anchor: .project, projectId: "project", rootId: "root"), localPath: project.path)
    ], inspect: { _ in .missing }, entries: { _ in [] }, tool: { ref in deck.appendingPathComponent("tools/" + ref.toolId).path })
    let fileName = rotating == "gemini" ? "oauth_creds.json" : rotating == "claude" ? ".credentials.json" : rotating == "codex" ? "auth.json" : "settings.json"
    let sourceFile = try PortablePath(anchor: scope == .project ? .project : .home,
      projectId: scope == .project ? "project" : nil, rootId: scope == .project ? "root" : nil,
      segments: ["profiles", "synthetic", fileName])
    let source = Settings.Source(id: "settings-profile-project", provider: rotating ?? "codex", profileId: "work",
      scope: scope, file: sourceFile, format: .json)
    memory.edit { $0.settingsSources = includeSettings ? [source] : [] }
    let settingsCapture = Settings.CapturePorts(inventory: {
      memory.record("settings.inventory")
      if memory.read({ $0.unavailableKinds.contains("ai-settings") }) { throw Injected.unavailable }
      return memory.read { .init(sources: $0.settingsSources, complete: !$0.failedKinds.contains("ai-settings")) }
    }, read: { _ in memory.record("settings.read"); return memory.read(\.settingBytes) },
      disposition: { _ in
        memory.read { state in
          switch state.mark {
          case .required: return .active
          case .notOnThisDevice, .syncOff: return .keepPublished
          case .onlyOnThisDevice: return .withheld
          }
        }
      }, lock: { secret in
        try authority.withMutation {
          let reference = "synthetic-secret-" + secret.sha256
          memory.edit { $0.secrets[reference] = secret.bytes }
          return reference
        }
      }, asset: { _ in
        let data = Data("synthetic-asset".utf8), ref = "synthetic-asset"
        try authority.withMutation { memory.edit { $0.secrets[ref] = data } }
        return .init(secretRef: ref, rawBytes: Int64(data.count), rawSha256: CloudSyncBytes.hash(data))
      }, paths: paths)
    let settingsPlace = Settings.PlacePorts(paths: paths, current: { _ in
      memory.read { state in
        switch state.mark {
        case .notOnThisDevice, .syncOff: return .notOnThisDevice
        case .onlyOnThisDevice: return .onlyOnThisDevice
        case .required: return .available(record: state.settingsRecord, revision: state.revision)
        }
      }
    }, unlock: { ref in
      try memory.read { guard let bytes = $0.secrets[ref] else { throw CloudFailure.secretsLocked }; return bytes }
    }, instanceHook: { _ in deck.appendingPathComponent("hook/instance-endpoint").path }, commit: { placement in
      if suspendWriter, let suspension { await suspension.hold() }
      try authority.withMutation {
        try memory.edit { state in
          guard placement.expectedRevision == state.revision, state.mark == .required else { throw CloudFailure.versionChanged }
          state.settingsOutput = placement.bytes
          state.settingsRecord = placement.record
          state.settingsCommits += 1
          state.revision = "revision-" + String(state.settingsCommits)
        }
      }
    }, readBack: { placement in
      memory.read { .init(bytes: $0.wrongSettingsReadback ? Data("wrong".utf8) : $0.settingsOutput, mode: placement.mode) }
    }, asset: { placement in
      let data = try memory.read { state in
        guard let bytes = state.secrets[placement.secretRef] else { throw CloudFailure.secretsLocked }
        return bytes
      }
      try authority.withMutation { memory.edit { $0.settingsOutput = data; $0.settingsRecord = placement.record } }
      return .init(rawBytes: Int64(data.count), rawSha256: CloudSyncBytes.hash(data), mode: placement.mode)
    }, readAsset: { placement in
      let data = memory.read(\.settingsOutput)
      return .init(rawBytes: Int64(data.count), rawSha256: CloudSyncBytes.hash(data), mode: placement.mode)
    })
    let installer = BackendCloudToolsInstallers.Arrival(disposition: { _ in
      memory.read { $0.mark == .syncOff ? .syncOff : $0.mark == .notOnThisDevice ? .notOnThisDevice : .required }
    }, resolveOfficial: { manifest, _ in
      memory.record("installer.resolve-official")
      return .init(source: manifest.source, package: manifest.package, version: "1.2.3",
        sha256: String(repeating: "c", count: 64), artifactId: "synthetic-official-artifact")
    }, observe: { request in
      memory.record("installer.observe")
      guard memory.read(\.installed) else { return nil }
      guard case .appOwned(let destination) = request.destination else { throw Injected.unavailable }
      return .init(version: "1.2.3", packageSHA256: request.package.sha256, executableName: "codex",
        executable: destination.appendingPathComponent("bin/codex"), packageVerified: true, executableVerified: true)
    }, authorize: { _, _ in memory.record("installer.authorize"); return true }, osConsent: { _ in
      memory.record("installer.os-consent"); return .satisfied
    }, stageVerified: { request in
      memory.record("installer.stage-verified")
      return .init(reference: "synthetic-staged", sha256: memory.read(\.badArtifact) ? String(repeating: "d", count: 64) : request.package.sha256)
    }, codingAI: { request, _ in
      try authority.withMutation {
        memory.record("installer.install")
        return memory.edit { state in
          state.operation = request.operationId
          if state.installStarted { return .started }
          state.installed = true
          return .completed
        }
      }
    }, helper: { _, _ in throw Injected.unavailable }, changed: { _ in memory.record("installer.changed") })
    let providerAuth = BackendArrivalProgramSignIns.Ports(inspect: { _ in memory.read(\.inspection) },
      authorize: { _, rpc in memory.edit { $0.authorizedRPC = rpc?.requestID }; return true },
      openProviderSignIn: { _ in
        try authority.withMutation { memory.edit { $0.providerOpened += 1; $0.inspection = .signedIn } }
      }, changed: { _ in memory.record("auth.changed") })
    let chatsCapture = BackendArrivalChats.CapturePorts(paths: paths, inventory: {
      if memory.read({ $0.unavailableKinds.contains("chats") }) { throw Injected.unavailable }
      return memory.read { .init(sources: $0.providerSources, complete: !$0.failedKinds.contains("chats")) }
    }, disposition: { _ in memory.read { $0.mark == .required ? .active : .keepPublished } },
      store: { input, version, raw, offset, length, hash in
        try authority.withMutation { try memory.storeRange(id: input.recordId, version: version, raw: raw, offset: offset, length: length, hash: hash) }
      })
    let providerHome = try PortablePath(anchor: .home, segments: ["profiles", "synthetic", "codex"])
    let branchHome = try PortablePath(anchor: .home, segments: ["profiles", "synthetic", "codex-branch"])
    let chatsPlace = BackendArrivalChats.PlacePorts(paths: paths, disposition: { _ in memory.read(\.mark) },
      target: { _ in .init(home: providerHome, branchHome: branchHome, localHead: nil, revision: "provider-revision") },
      raw: { record in memory.receive(id: record.recordId) }, retain: { record in
        try authority.withMutation { memory.edit { $0.kept.insert(record.recordId) } }
      }, commit: { plan in
        var output = Data()
        try plan.projection.project(entry: plan.entry, original: plan.raw.read) { _, bytes in output.append(bytes) }
        try authority.withMutation {
          try memory.edit { state in
            guard !state.activeTarget else { throw BackendArrivalChats.Failure.ownerConflict }
            state.nativeOutput[plan.record.recordId] = output
          }
        }
      }, readBack: { plan in
        let output = try memory.read { state in
          guard let bytes = state.nativeOutput[plan.record.recordId] else { throw Injected.unavailable }
          return bytes
        }
        let hash = try plan.projection.normalizedHash(entry: plan.entry, read: { try Self.portion(output, $0, $1) })
        return .init(normalizedSha256: hash, resumeFound: !memory.read(\.wrongResume))
      })
    let appCapture = App.CapturePorts(paths: paths, sourceIds: Self.sourceIds, inventory: {
      if memory.read({ !$0.unavailableKinds.isDisjoint(with: ["app-chats", "memory"]) }) { throw Injected.unavailable }
      return memory.read { .init(sources: $0.appSources, enumerated: $0.appEnumerated,
        complete: $0.failedKinds.isDisjoint(with: ["app-chats", "memory"])) }
    }, disposition: { _ in memory.read { $0.mark == .required ? .active : .keepPublished } },
      store: { input, version, raw, offset, length, hash in
        try authority.withMutation { try memory.storeRange(id: input.identity.recordId, version: version,
          raw: raw, offset: offset, length: length, hash: hash) }
      })
    let targetRoot = try PortablePath(anchor: .deck)
    let knowledgeRoot = try PortablePath(anchor: .deck, segments: ["knowledge"])
    let appPlace = App.PlacePorts(paths: paths, disposition: { _ in memory.read(\.mark) },
      raw: { record in memory.receive(id: record.identity.recordId) }, retain: { record in
        try authority.withMutation { memory.edit { $0.kept.insert(record.identity.recordId) } }
      }, target: { record in
        let archive = memory.read(\.inertTarget) || record.archiveOnly
        let destination: PortablePath
        if archive { destination = try PortablePath(anchor: .deck, segments: ["archive", record.identity.recordId]) }
        else if record.owner == .knowledge {
          let local = try BackendCloudBrainFlow.knowledgePath(relative: record.relative, project: project,
            knowledgeRoot: URL(fileURLWithPath: paths.project(knowledgeRoot)))
          destination = try paths.export(local.path)
        } else { destination = record.identity.file }
        return .init(root: targetRoot, destination: destination, revision: "app-revision", active: memory.read(\.activeTarget),
          inertArchive: archive, knowledgeRoot: record.owner == .knowledge ? knowledgeRoot : nil)
      }, commit: { plan in
        var output = Data()
        try plan.projection.project(entry: plan.entry, original: plan.raw.read) { _, bytes in output.append(bytes) }
        try authority.withMutation {
          try memory.edit { state in
            guard !state.activeTarget else { throw App.Failure.ownerConflict }
            state.nativeOutput[plan.record.identity.recordId] = output
          }
        }
      }, readBack: { plan in
        let output = try memory.read { state in
          guard let bytes = state.nativeOutput[plan.record.identity.recordId] else { throw Injected.unavailable }
          return bytes
        }
        let hash = try plan.projection.normalizedHash(entry: plan.entry, read: { try Self.portion(output, $0, $1) })
        let links: App.Identity = memory.read(\.wrongLinks)
          ? .init(recordId: "wrong", conversationId: "wrong", kind: .chat, file: plan.record.identity.file) : plan.record.identity
        return .init(normalizedSha256: hash, links: links)
      })
    let entries = AI.Entries(current: { memory.read(\.known) }, settingsEntry: { record in
      let old = memory.read { $0.known.first { $0.kind == "ai-settings" && $0.recordId == record.recordId } }
      let file = record.files.first
      var encoded = try Self.encodedEntry(record, kind: "ai-settings", id: record.recordId,
        projectId: file?.projectId, rootId: file?.rootId)
      if let old, old.versionId != encoded.0.versionId {
        encoded = try Self.encodedEntry(record, kind: "ai-settings", id: record.recordId, parents: [old.versionId],
          projectId: file?.projectId, rootId: file?.rootId)
      }
      memory.edit { $0.payloads[record.recordId] = encoded.1 }
      return encoded.0
    }, settingsRecord: { try CloudWire.decode(Settings.Record.self, from: CloudWire.canonical($0.payload)) },
      programInventory: {
        if memory.read({ $0.unavailableKinds.contains("ai-programs") }) { throw Injected.unavailable }
        let complete = memory.read { !$0.failedKinds.contains("ai-programs") }, found = memory.read(\.programEntries)
        return .init(scanComplete: complete, entries: AsyncThrowingStream { stream in
          for entry in found { stream.yield(entry) }
          stream.finish()
        })
      }, programManifest: { try CloudWire.decode(BackendArrivalPrograms.Manifest.self, from: CloudWire.canonical($0.payload)) })
    let bytes = AI.Bytes(read: { entry, offset, maximum in try Self.portion(memory.raw(entry.recordId), offset.value, maximum) },
      stage: { entry in try authority.withMutation { memory.edit { $0.staged[entry.recordId] = Data() } } },
      write: { entry, offset, bytes in
        try authority.withMutation {
          try memory.edit { state in
            guard var data = state.staged[entry.recordId], offset.value == Int64(data.count) else { throw Injected.wrongBytes }
            data.append(bytes)
            state.staged[entry.recordId] = data
          }
        }
      }, verify: { entry in
        try memory.read { state in
          guard let data = state.staged[entry.recordId], Int64(data.count) == entry.rawBytes.value,
            CloudSyncBytes.hash(data) == entry.rawSha256 else { throw Injected.wrongBytes }
        }
      }, abandon: { entry in memory.edit { _ = $0.staged.removeValue(forKey: entry.recordId) } }, cancel: {
        memory.edit { $0.staged = [:]; $0.calls.append("bytes.cancel") }
      })
    let whatsApp = App.WhatsAppPorts(merge: { incoming, _ in
      try authority.withMutation {
        try memory.edit { state in
          guard state.moveHeld else { throw Injected.noLease }
          if state.newerWhatsAppChoice, let existing = state.whatsapp { return existing }
          var merged = incoming
          merged.offset = max(state.whatsapp?.offset ?? 0, incoming.offset ?? 0)
          state.whatsapp = merged
          return merged
        }
      }
    }, sessionArrived: { cloud, local, name in
      try authority.withMutation {
        try memory.edit { state in
          guard state.moveHeld, var record = state.whatsapp, record.cloudSessionID == cloud else { throw Injected.noLease }
          record.receiver = .session(id: local, name: name)
          record.readerID = Self.device
          state.whatsapp = record
          state.readerCount = 1
          state.handoffs += 1
        }
      }
    }, readBack: { _ in
      try memory.read { state in
        guard state.moveHeld, var record = state.whatsapp else { throw Injected.noLease }
        if state.wrongWhatsAppReadback { record.offset = 0 }
        return record
      }
    })
    let owners = AI.Owners(settingsCapture: settingsCapture, settingsPlace: settingsPlace, installer: installer,
      providerAuth: providerAuth, chatsCapture: chatsCapture, chatsPlace: chatsPlace, appCapture: appCapture, appPlace: appPlace,
      entries: entries, bytes: bytes, disposition: { _ in memory.read(\.mark) }, signInRequirements: { entries in
        entries.contains(where: { $0.kind == "ai-programs" }) ? [.init(provider: "codex", profileId: "work")] : []
      }, localSessionRequirements: {
        .init(programs: includeProgram ? memory.read(\.requestedPrograms) : [],
          providers: includeProgram ? [.init(provider: "codex", profileId: "work")] : [],
          settingsProviders: [.init(provider: source.provider, profileId: "work")],
          projectId: scope == .project ? "project" : nil)
      }, sessionRows: { memory.read(\.rows) }, whatsApp: whatsApp, withSessionMove: { _, operation in
        try authority.withMutation { memory.edit { $0.moveHeld = true } }
        defer { memory.edit { $0.moveHeld = false } }
        if suspendMove, let suspension { await suspension.hold() }
        try await operation("arrived-local-session")
      }, observe: {
        let pair = AsyncStream<AI.Event>.makeStream()
        memory.edit { $0.observeCount += 1; $0.eventContinuation = pair.continuation }
        return .init(events: pair.stream, cancel: {
          memory.edit { $0.cancelCount += 1; $0.eventContinuation = nil }
          pair.continuation.finish()
        })
      }, lifecycle: { _ in memory.read(\.lifecycle) }, manual: .init(contents: {
        memory.edit { $0.manualReads += 1 }
        return []
      }), toolScope: { _, args in
        .init(subject: Self.subject, revision: memory.read(\.scopeRevision), providers: Set(args["provider"].string.map { [$0] } ?? ["codex"]))
      }, report: { _ in memory.record("reported-unavailable") })
    if includeProgram {
      let manifest = BackendArrivalPrograms.Manifest(toolId: "codex", source: .vendor, package: "official-codex",
        version: "1.2.3", executableNames: ["codex"])
      let encoded = try Self.encodedEntry(manifest, kind: "ai-programs", id: "program-codex")
      memory.edit { $0.programEntries = [encoded.0]; $0.payloads[encoded.0.recordId] = encoded.1 }
    }
    let runtime = try AI.Runtime(authority: authority, platform: "macos-arm64", toolsRoot: deck.appendingPathComponent("tools"),
      brainEpoch: 3, owners: owners, sourceChanged: { kind in memory.edit { $0.changes.append(kind) } },
      changed: { _ in memory.record("presentation.changed") })
    return .init(runtime: runtime, authority: authority, lifetime: lifetime, memory: memory, root: root, suspension: suspension)
  }

  private func setupEntries(_ fixture: Fixture) async throws -> [ArrivalEntry] {
    let settings = try await fixture.capture("ai-settings")
    let programs = try await fixture.capture("ai-programs")
    return settings + programs
  }

  private func addAppSource(_ fixture: Fixture, owner: App.Owner = .app, draft: Bool = false,
    whatsapp: [App.WhatsAppHandoff] = []) throws {
    let knowledge = owner == .knowledge
    let sourceId = owner == .providerKnowledge ? "provider-knowledge" : owner == .knowledge ? "knowledge"
      : owner == .flow ? "flow" : owner == .hootKnowledge ? "hoot" : owner == .hoot ? "hoot-chat"
      : draft ? "drafts/outgoing" : "session-chats"
    let relative = knowledge ? "original-key/project.json" : draft ? "outgoing.json" : "tab/new-engine/chat.json"
    let path = try PortablePath(anchor: .deck, segments: (knowledge ? "knowledge/" + relative : "session-chats/" + relative).split(separator: "/").map(String.init))
    let identity = App.Identity(recordId: "app-record", conversationId: "session-row", kind: draft ? .draft : .chat, file: path,
      projectId: "project", rootId: "root", links: ["session-row"], row: .init(id: "session-row", name: "Original session name",
        type: .chat, provider: .codex, profileId: "work", projectId: "project"), whatsapp: whatsapp)
    let raw: Data
    if knowledge {
      raw = try NativeRPCValue.object([.init("project", .string(fixture.root.appendingPathComponent("project").path)),
        .init("text", .string("a project's log is work"))]).encodedJSON()
    } else { raw = Data("{\"events\":[{\"text\":\"keep the old words\"}],\"pid\":9,\"queuedMessages\":[\"unsent\"]}".utf8) }
    let source = App.Source(owner: owner, sourceId: sourceId, relative: relative, identity: identity,
      length: Int64(raw.count), modifiedAt: 1, open: { .init(length: Int64(raw.count),
        read: { try Self.portion(raw, $0, $1) }, unchanged: { true }) })
    fixture.memory.edit { $0.appSources = [source]; $0.payloads[identity.recordId] = raw; $0.rows = [identity.row].compactMap { $0 } }
  }

  private func addProviderSource(_ fixture: Fixture) async throws {
    let home = fixture.root.appendingPathComponent("provider-profile")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let cwd = fixture.root.appendingPathComponent("project").path
    let meta = try NativeRPCValue.object([.init("type", .string("session_meta")), .init("payload", .object([
      .init("id", .string(Self.conversation)), .init("cwd", .string(cwd)), .init("timestamp", .string("2001-01-01T00:00:00Z"))
    ]))]).encodedJSON()
    let raw = meta + Data("\n{\"type\":\"response_item\",\"payload\":{\"text\":\"original old chat\"}}\n".utf8)
    let sessions = home.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try raw.write(to: sessions.appendingPathComponent("raw.jsonl"))
    let roots = try BackendCloudConversationHomes.roots([.init(homeID: "owned-profile", profileID: "work", provider: .codex, directory: home)])
    let root = try #require(roots.first { $0.relativePrefix == "sessions" })
    let enumerator = try CloudConversationEnumerator(roots: [root])
    let file = try #require(try await enumerator.next())
    let source = BackendArrivalChats.Source(recordId: "provider-record", homeId: "owned-profile", file: file,
      conversationId: Self.conversation, workingDirectory: try PortablePath(anchor: .project, projectId: "project", rootId: "root"),
      format: .codexJSONL, layout: "sessions/2001/01/01/rollout-old-" + Self.conversation + ".jsonl",
      name: "Old failed agent job")
    fixture.memory.edit { $0.providerSources = [source]; $0.payloads[source.recordId] = raw }
  }

  private nonisolated static func whatsapp() -> WhatsAppAgentRecord {
    var record = WhatsAppAgentRecord(id: "wa-synthetic", name: "Synthetic WhatsApp", receiver: .session(id: "source-local", name: "Original session name"),
      readerID: "source-reader", creator: "user:synthetic", offset: 841, addedAt: 1, sending: false)
    record.keyID = "synthetic-fingerprint"
    record.cloudSessionID = "session-row"
    return record
  }

  private func access(_ fixture: Fixture, request: UUID) -> BackendDeckToolsAppAccess {
    let memory = fixture.memory
    return .init(caller: { _ in .init(kind: .session, sessionID: "synthetic-caller") },
      knownFolder: { _, _ in throw Injected.unavailable }, session: { _, _ in throw Injected.unavailable },
      runnableProject: { _, _ in throw Injected.unavailable }, rpc: { _ in
        memory.record("tool.rpc")
        return .init(caller: .pairedDevice, ownerID: "synthetic-caller", requestID: request, capabilities: ["synthetic-grant"])
      }, authorize: { _, _, _, _, _, _ in
        memory.record("tool.approval")
        if memory.read(\.changeScopeDuringApproval) { memory.edit { $0.scopeRevision = "grant-2" } }
      }, record: { _, _, _, _ in memory.record("tool.audit") })
  }

  private func caller(_ ids: Set<String>, cancellation: BackendMCPCancellation = BackendMCPCancellation()) -> BackendMCPCallContext {
    .init(sessionID: "synthetic-caller", machineID: "synthetic-machine", projectRoot: nil, attended: false,
      allowedTools: ids, allowedTiers: [.read, .act], cancellation: cancellation)
  }

  @Test func runtimeFactoryHasTheFrozenNameAndAIConformance() {
    #expect(NSClassFromString("TDArrivalW4AIFactory") as? any NativeArrivalAIFactory.Type != nil)
    let discovered = NativeArrivalWave.factories { $0 == "TDArrivalW4AIFactory" ? NativeArrivalW4AIFactory.self : nil }
    #expect(discovered.count == 1)
  }

  @Test(arguments: [0, 1, 2])
  func offFreeAndMissingOwnersDoNotResolveOrStartAnything(_ caseId: Int) async throws {
    var calls = 0
    let attachment = try await NativeArrivalW4AI.admitted(enabled: caseId != 0, entitled: caseId != 1,
      hasOwners: caseId != 2) {
      calls += 1
      throw AI.Failure.ownerBindingUnavailable
    }
    #expect(attachment.id == "w4")
    #expect(attachment.source == nil && attachment.placement == nil && attachment.manual == nil)
    try await attachment.start()
    try await attachment.beforeLocalSession()
    await attachment.stop()
    #expect(calls == 0)
  }

  @Test func enabledAdmissionDoesNotAcknowledgeMissingOwnerBinding() async throws {
    await #expect(throws: AI.Failure.ownerBindingUnavailable) {
      _ = try await NativeArrivalW4AI.admitted(enabled: true, entitled: true, hasOwners: true) {
        throw AI.Failure.ownerBindingUnavailable
      }
    }
  }

  @Test func activeAttachmentHasExactRoutesAndNoGlobalRemovalOwner() async throws {
    let f = try await fixture(); defer { f.remove() }
    let attachment = f.runtime.attachment(perform: { _, _ in })
    #expect(attachment.id == "w4" && attachment.sourceKinds == AI.sourceKinds)
    #expect(attachment.placementKinds == AI.placementKinds && attachment.payloadTypes == ["app-chat-2"])
    #expect(attachment.source != nil && attachment.placement != nil && attachment.manual != nil)
    #expect(attachment.removal == nil)
    #expect(f.memory.read(\.calls).isEmpty)
    await attachment.stop()
  }

  @Test func barrierRefusesUnknownInventoryAndAcceptsExplicitEmptyCatalog() async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    await #expect(throws: AI.Failure.notReady) { try await f.runtime.beforeLocalSession() }
    try await f.select([])
    try await f.runtime.beforeLocalSession()
    #expect(await f.runtime.snapshot().settings.ready)
    await f.runtime.stop()
  }

  @Test(arguments: [false, true])
  func incompleteOrMissingKindInvalidatesAFormerlyReadyCut(_ missingKind: Bool) async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    try await f.select([])
    await #expect(throws: AI.Failure.incompleteCatalog) {
      try await f.select([], complete: missingKind, kinds: missingKind ? AI.sourceKinds.subtracting(["ai-settings"]) : AI.sourceKinds)
    }
    await #expect(throws: AI.Failure.notReady) { try await f.runtime.beforeLocalSession() }
    await f.runtime.stop()
  }

  @Test(arguments: [Settings.Scope.home, .profile, .project])
  func allSettingsScopesCarrySafeCredentialsThroughTheLockedOwner(_ scope: BackendArrivalAISettings.Scope) async throws {
    let f = try await fixture(scope: scope); defer { f.remove() }
    let entries = try await f.capture("ai-settings")
    let record = try CloudWire.decode(Settings.Record.self, from: CloudWire.canonical(#require(entries.first).payload))
    #expect(record.scope == scope && record.profileId == "work")
    #expect(record.secretRefs.count >= 2)
    #expect(!String(decoding: record.document, as: UTF8.self).contains("synthetic-static-key"))
    #expect(f.memory.read { !$0.secrets.isEmpty })
    await f.runtime.stop()
  }

  @Test(arguments: ["codex", "claude", "gemini"])
  func rotatingAuthenticationIsExcludedBeforeAnyRead(_ provider: String) async throws {
    let f = try await fixture(rotating: provider); defer { f.remove() }
    #expect(try await f.capture("ai-settings").isEmpty)
    #expect(!f.memory.read(\.calls).contains("settings.read"))
    #expect(f.memory.read(\.secrets).isEmpty)
    await f.runtime.stop()
  }

  @Test(arguments: ["ai-settings", "ai-programs", "chats", "app-chats", "memory"])
  func incompleteScansCannotBecomeCompleteEmptySources(_ kind: String) async throws {
    let f = try await fixture(); defer { f.remove() }
    f.memory.edit { $0.failedKinds = [kind] }
    await #expect(throws: (any Error).self) { _ = try await f.capture(kind) }
    #expect(f.memory.read(\.known).isEmpty)
    await f.runtime.stop()
  }

  @Test(arguments: ["ai-settings", "ai-programs", "chats", "app-chats", "memory"])
  func failedRootNeverSuppliesDeleteAuthority(_ kind: String) async throws {
    let f = try await fixture(); defer { f.remove() }
    let previous = try await f.capture("ai-programs")
    f.memory.edit { $0.unavailableKinds = [kind] }
    await #expect(throws: (any Error).self) { _ = try await f.capture(kind) }
    #expect(f.memory.read(\.known) == previous)
    await f.runtime.stop()
  }

  @Test func settingsCommitReadbackAndProgramObservationOpenOneBarrier() async throws {
    let f = try await fixture(); defer { f.remove() }
    let entries = try await setupEntries(f)
    try await f.select(entries)
    await #expect(throws: AI.Failure.notReady) { try await f.runtime.beforeLocalSession() }
    for entry in entries { _ = try await f.commit(entry) }
    try await f.runtime.beforeLocalSession()
    #expect(f.memory.read(\.settingsCommits) == 1)
    #expect(f.memory.read(\.installed))
    #expect(String(decoding: f.memory.read(\.settingsOutput), as: UTF8.self).contains("synthetic-static-key"))
    #expect(f.memory.read(\.calls).contains("installer.stage-verified"))
    await f.runtime.stop()
  }

  @Test func wrongSettingsReadbackCannotEmitAReceiptOrOpenLaunch() async throws {
    let f = try await fixture(includeProgram: false); defer { f.remove() }
    let entries = try await f.capture("ai-settings")
    try await f.select(entries)
    f.memory.edit { $0.wrongSettingsReadback = true }
    await #expect(throws: AI.Failure.notReady) { _ = try await f.commit(#require(entries.first)) }
    await #expect(throws: AI.Failure.notReady) { try await f.runtime.beforeLocalSession() }
    await f.runtime.stop()
  }

  @Test func instanceHookIsRegeneratedByThisInstanceRatherThanCopied() async throws {
    let f = try await fixture(includeProgram: false); defer { f.remove() }
    let old = try #require(f.memory.read { $0.settingsSources.first })
    let source = Settings.Source(id: old.id, provider: old.provider, profileId: old.profileId, file: old.file,
      format: .json, declarations: [.init(pointer: "/hooks/Stop/0/command", projection: .instanceHook("synthetic-stop"))])
    f.memory.edit {
      $0.settingsSources = [source]
      $0.settingBytes = Data("{\"hooks\":{\"Stop\":[{\"command\":\"source/hook-endpoint.conf\"}]}}".utf8)
    }
    let entry = try #require(try await f.capture("ai-settings").first)
    #expect(!entry.payload.raw.compact.contains("source/hook-endpoint.conf"))
    try await f.select([entry])
    _ = try await f.commit(entry)
    let placed = try NativeRPCValue.parseJSON(f.memory.read(\.settingsOutput))
    #expect(placed["hooks"]["Stop"].elements?.first?["command"].string == f.root.appendingPathComponent("deck/hook/instance-endpoint").path)
    await f.runtime.stop()
  }

  @Test func settingsAssetsUseTheirSealedStreamAndActualDigestReadback() async throws {
    let f = try await fixture(includeProgram: false); defer { f.remove() }
    let source = Settings.Source(id: "asset", provider: "codex", profileId: "work",
      file: try PortablePath(anchor: .home, segments: ["skills", "guard.py"]), format: .asset, role: .asset, executable: true)
    f.memory.edit { $0.settingsSources = [source] }
    let entry = try #require(try await f.capture("ai-settings").first)
    try await f.select([entry])
    _ = try await f.commit(entry)
    try await f.runtime.beforeLocalSession()
    #expect(f.memory.read(\.settingsOutput) == Data("synthetic-asset".utf8))
    #expect(!f.memory.read(\.calls).contains("settings.read"))
    await f.runtime.stop()
  }

  @Test func deletingARequiredSettingAfterPlacementCannotReuseCachedReadiness() async throws {
    let f = try await fixture(includeProgram: false); defer { f.remove() }
    let entries = try await f.capture("ai-settings")
    try await f.select(entries)
    _ = try await f.commit(#require(entries.first))
    f.memory.edit { $0.mark = .notOnThisDevice }
    await #expect(throws: AI.Failure.notReady) { try await f.runtime.beforeLocalSession() }
    #expect(f.memory.read(\.settingsCommits) == 1)
    await f.runtime.stop()
  }

  @Test func unchangedFieldsKeepOriginalStampsAndChangedFilesKeepParents() async throws {
    let f = try await fixture(); defer { f.remove() }
    let first = try #require(try await f.capture("ai-settings").first)
    let old = try CloudWire.decode(Settings.Record.self, from: CloudWire.canonical(first.payload))
    f.memory.edit { $0.settingBytes = Data("{\"model\":\"changed-model\",\"api_key\":\"synthetic-static-key\"}".utf8) }
    let next = try #require(try await f.capture("ai-settings").first)
    let record = try CloudWire.decode(Settings.Record.self, from: CloudWire.canonical(next.payload))
    #expect(record.fields["/api_key"] == old.fields["/api_key"])
    #expect(next.parents == [first.versionId] && next.versionId != first.versionId)
    await f.runtime.stop()
  }

  @Test(arguments: [false, true])
  func accountSwitchAndStopAreRecheckedInsideTheActualWriterLease(_ stopOnly: Bool) async throws {
    let f = try await fixture(includeProgram: false, suspendWriter: true); defer { f.remove() }
    let entries = try await f.capture("ai-settings")
    try await f.select(entries)
    let work = Task { try await f.commit(#require(entries.first)) }
    let gate = try #require(f.suspension)
    await gate.started()
    if stopOnly { await f.runtime.stop() } else { f.lifetime.invalidate() }
    await gate.release()
    await #expect(throws: (any Error).self) { _ = try await work.value }
    #expect(f.memory.read(\.settingsCommits) == 0)
    await f.runtime.stop()
  }

  @Test func unverifiedArtifactCannotReachTheExistingInstaller() async throws {
    let f = try await fixture(includeSettings: false); defer { f.remove() }
    let entries = try await f.capture("ai-programs")
    try await f.select(entries)
    f.memory.edit { $0.badArtifact = true }
    await #expect(throws: AI.Failure.notReady) { _ = try await f.commit(#require(entries.first)) }
    #expect(!f.memory.read(\.calls).contains("installer.install"))
    await f.runtime.stop()
  }

  @Test func unrelatedHelperDoesNotBlockTheActualRequiredProvider() async throws {
    let f = try await fixture(includeSettings: false); defer { f.remove() }
    let helper = BackendArrivalPrograms.Manifest(toolId: "unrelated-helper", source: .npm, package: "synthetic-helper",
      version: "1.2.3", executableNames: ["synthetic-helper"])
    let entry = try Self.encodedEntry(helper, kind: "ai-programs", id: "program-helper").0
    f.memory.edit { $0.programEntries.append(entry) }
    let entries = try await f.capture("ai-programs")
    try await f.select(entries)
    let required = try #require(entries.first { $0.recordId == "program-codex" })
    _ = try await f.commit(required)
    try await f.runtime.beforeLocalSession()
    #expect(await f.runtime.snapshot().programs.programs.contains { $0.toolId == "unrelated-helper" && $0.state == .waiting })
    f.memory.edit { $0.requestedPrograms.insert("unrelated-helper") }
    await #expect(throws: AI.Failure.notReady) { try await f.runtime.beforeLocalSession() }
    await f.runtime.stop()
  }

  @Test func installerCompletionEventUsesTheOriginalOperationAndFreshObservation() async throws {
    let f = try await fixture(includeSettings: false); defer { f.remove() }
    let entry = try #require(try await f.capture("ai-programs").first)
    try await f.select([entry])
    f.memory.edit { $0.installStarted = true }
    await #expect(throws: AI.Failure.notReady) { _ = try await f.commit(entry) }
    let operation = try #require(f.memory.read(\.operation))
    f.memory.edit { $0.installed = true; $0.lifecycle = [.installerFinished(toolId: "codex", operationId: operation)] }
    try await f.runtime.event("installer.finished")
    _ = try await f.runtime.verifyAndCommit(entry: entry)
    #expect(f.memory.read(\.changes) == ["ai-programs"])
    #expect(f.memory.read(\.calls).filter { $0 == "installer.install" }.count == 1)
    await f.runtime.stop()
  }

  @Test(arguments: [BackendArrivalProgramSignIns.Inspection.signedIn, .notRequired, .deviceBoundRotatingSignIn, .safeCredentialsWaiting, .unavailable])
  func onlyGenuinelyDeviceBoundAuthCreatesASignInRow(_ inspection: BackendArrivalProgramSignIns.Inspection) async throws {
    let f = try await fixture(includeSettings: false); defer { f.remove() }
    f.memory.edit { $0.inspection = inspection }
    try await f.select(try await f.capture("ai-programs"))
    #expect(await f.runtime.snapshot().signIns.rows.count == (inspection == .deviceBoundRotatingSignIn ? 1 : 0))
    #expect(f.memory.read(\.providerOpened) == 0)
    await f.runtime.stop()
  }

  @Test(arguments: [BackendArrivalProgramSignIns.Inspection.deviceBoundRotatingSignIn, .safeCredentialsWaiting, .signedIn])
  func providerActionRetainsTheRPCAndDoesNotOpenSafeCredentialWaits(_ inspection: BackendArrivalProgramSignIns.Inspection) async throws {
    let f = try await fixture(includeSettings: false); defer { f.remove() }
    f.memory.edit { $0.inspection = inspection }
    try await f.select(try await f.capture("ai-programs"))
    let rpc = NativeRPCContext(caller: .pairedDevice, ownerID: "synthetic-caller")
    #expect(try await f.runtime.action(.providerSignIn(provider: "codex"), context: rpc))
    #expect(f.memory.read(\.providerOpened) == (inspection == .deviceBoundRotatingSignIn ? 1 : 0))
    if inspection == .deviceBoundRotatingSignIn { #expect(f.memory.read(\.authorizedRPC) == rpc.requestID) }
    #expect(try await f.runtime.action(.open, context: rpc) == false)
    await f.runtime.stop()
  }

  @Test func toolSignInUsesApprovalRPCThenTheSingleRoutesDispatcher() async throws {
    let f = try await fixture(includeSettings: false); defer { f.remove() }
    f.memory.edit { $0.inspection = .deviceBoundRotatingSignIn }
    try await f.select(try await f.capture("ai-programs"))
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw Injected.unavailable },
      current: { true }, keyEpoch: { 3 }, disposition: { _ in .required })
    let routes = BackendArrivalComposition.Routes(records: records)
    try await routes.attach(f.runtime.attachment(perform: { try await routes.perform($0, context: $1) }))
    let request = UUID()
    let tools = try await routes.toolDefinitions(access: access(f, request: request))
    let tool = try #require(tools.first { $0.spec.id == "cloud.arrival.ai.sign_in" })
    _ = try await tool.handler(caller([tool.spec.id]), .object([.init("provider", .string("codex"))]))
    #expect(f.memory.read(\.authorizedRPC) == request)
    let calls = f.memory.read(\.calls)
    #expect(try #require(calls.firstIndex(of: "tool.approval")) < #require(calls.firstIndex(of: "tool.rpc")))
    #expect(f.memory.read(\.manualReads) == 0)
    await routes.stop()
  }

  @Test func aGrantChangeDuringToolApprovalPreventsSignIn() async throws {
    let f = try await fixture(includeSettings: false); defer { f.remove() }
    f.memory.edit { $0.inspection = .deviceBoundRotatingSignIn; $0.changeScopeDuringApproval = true }
    try await f.select(try await f.capture("ai-programs"))
    let tools = try await f.runtime.tools(access: access(f, request: UUID()), perform: { _, _ in Issue.record("Must not dispatch") })
    let tool = try #require(tools.first { $0.spec.id.hasSuffix("sign_in") })
    await #expect(throws: AI.Failure.staleCatalog) {
      _ = try await tool.handler(caller([tool.spec.id]), .object([.init("provider", .string("codex"))]))
    }
    #expect(f.memory.read(\.providerOpened) == 0 && !f.memory.read(\.calls).contains("tool.rpc"))
    await f.runtime.stop()
  }

  @Test func toolsHaveNoBinSelectorAndNeverCallManualAccess() async throws {
    let f = try await fixture(); defer { f.remove() }
    let tools = try await f.runtime.tools(access: access(f, request: UUID()), perform: { _, _ in })
    #expect(tools.count == 2 && tools.allSatisfy { !$0.spec.id.contains("bin") })
    let tool = try #require(tools.first { $0.spec.id.hasSuffix("status") })
    await #expect(throws: (any Error).self) {
      _ = try await tool.handler(caller([tool.spec.id]), .object([.init("bin", .bool(true))]))
    }
    _ = try await tool.handler(caller([tool.spec.id]), .object([]))
    #expect(f.memory.read(\.manualReads) == 0)
    await f.runtime.stop()
  }

  @Test func providerHistoryUsesPinnedRawBytesAndNativeResumeReadbackWithoutAgeCutoff() async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    try await addProviderSource(f)
    let entry = try #require(try await f.capture("chats").first)
    try await f.select([entry])
    _ = try await f.commit(entry)
    #expect(f.memory.read(\.kept).contains("provider-record"))
    let output = try #require(f.memory.read { $0.nativeOutput["provider-record"] })
    #expect(String(decoding: output, as: UTF8.self).contains("original old chat"))
    #expect(entry.keyEpoch == 3 && entry.payloadType == "provider-chat-2")
    await f.runtime.stop()
  }

  @Test func missingNativeResumeLookupCannotProduceAProviderReceipt() async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    try await addProviderSource(f)
    let entry = try #require(try await f.capture("chats").first)
    try await f.select([entry])
    f.memory.edit { $0.wrongResume = true }
    await #expect(throws: BackendArrivalChats.Failure.ownerVerification) { _ = try await f.commit(entry) }
    await f.runtime.stop()
  }

  @Test(arguments: [App.Owner.app, .hoot, .hootKnowledge, .knowledge, .providerKnowledge, .flow])
  func everyAppHootAndKnowledgeOwnerUsesItsNaturalKindAndAppChatPayload(_ owner: BackendArrivalAppChats.Owner) async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    try addAppSource(f, owner: owner)
    let kind = [App.Owner.app, .hoot].contains(owner) ? "app-chats" : "memory"
    let entry = try #require(try await f.capture(kind).first)
    #expect(entry.payloadType == "app-chat-2" && AI.Runtime.owns(entry))
    try await f.select([entry])
    _ = try await f.commit(entry)
    #expect(f.memory.read(\.kept).contains("app-record"))
    #expect(f.memory.read { $0.nativeOutput["app-record"] != nil })
    await f.runtime.stop()
  }

  @Test func incompleteExpectedAppSourceRegistryCannotPublishAnEmptyKnowledgeRoot() async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    f.memory.edit { $0.appEnumerated.remove("provider-knowledge") }
    await #expect(throws: AI.Failure.incompleteSource) { _ = try await f.capture("memory") }
    await f.runtime.stop()
  }

  @Test func approvedRootPlannerIncludesNewEngineKnowledgeAndProjectLogs() async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    let data = f.root.appendingPathComponent("registry-data"), hoot = f.root.appendingPathComponent("registry-hoot")
    let provider = BackendCloudBrainFilesSource(sourceId: "provider-knowledge", root: f.root.appendingPathComponent("provider-notes"),
      include: ["**"], exclude: [], projection: .createOnly(transform: nil))
    let planned = try AI.appRoots(dataRoot: data, hootRoot: hoot, projects: [], providerKnowledge: [provider],
      resolveProject: { _, _ in nil }, identify: { _, source, relative in
        .init(recordId: try CloudConversationIdentity.uuid(["registry-record", source, relative]),
          conversationId: "registry-session", kind: .spec,
          file: try PortablePath(anchor: .deck, segments: source.split(separator: "/").map(String.init) + relative.split(separator: "/").map(String.init)))
      })
    #expect(planned.sourceIds == Self.sourceIds)
    for root in planned.roots { try FileManager.default.createDirectory(at: root.source.root, withIntermediateDirectories: true) }
    let items = [(data.appendingPathComponent("session-chats/row/new-engine/chat.json"), "{}"),
      (hoot.appendingPathComponent("runs/project.log"), "project-owned diagnostic history"),
      (provider.root.appendingPathComponent("notes.md"), "provider knowledge")]
    for (file, text) in items {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data(text.utf8).write(to: file)
    }
    let cut = try await planned.inventory()
    #expect(cut.complete && cut.enumerated == planned.sourceIds)
    #expect(cut.sources.contains { $0.relative == "row/new-engine/chat.json" && $0.owner == .app })
    #expect(cut.sources.contains { $0.relative == "runs/project.log" && $0.owner == .hootKnowledge })
    #expect(cut.sources.contains { $0.relative == "notes.md" && $0.owner == .providerKnowledge })
    await f.runtime.stop()
  }

  @Test func accountMemoryRecordWriterIsNotClaimedByAppChatPlacement() async throws {
    let f = try await fixture(); defer { f.remove() }
    let other = try Self.encodedEntry(CloudValue(.object([])), kind: "memory", id: "account-record").0
    #expect(!AI.Runtime.owns(other))
    let attachment = f.runtime.attachment(perform: { _, _ in })
    #expect(try await attachment.disposition(other) == nil)
    #expect(f.memory.read(\.nativeOutput).isEmpty)
    await f.runtime.stop()
  }

  @Test func draftAndFlowPayloadsRemainInertAndRawKeeperStaysReadable() async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    try addAppSource(f, draft: true)
    let entry = try #require(try await f.capture("app-chats").first)
    try await f.select([entry])
    _ = try await f.commit(entry)
    let raw = try f.memory.raw("app-record")
    #expect(f.memory.read { $0.nativeOutput["app-record"] == raw })
    #expect(f.memory.read(\.providerOpened) == 0 && f.memory.read(\.handoffs) == 0)
    await f.runtime.stop()
  }

  @Test(arguments: [false, true])
  func activeAppTargetsAndWrongLinkReadbackCannotBeAcknowledged(_ wrongLinks: Bool) async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    try addAppSource(f)
    let entry = try #require(try await f.capture("app-chats").first)
    try await f.select([entry])
    f.memory.edit { $0.activeTarget = !wrongLinks; $0.wrongLinks = wrongLinks }
    await #expect(throws: (any Error).self) { _ = try await f.commit(entry) }
    if !wrongLinks { #expect(f.memory.read(\.nativeOutput).isEmpty) }
    await f.runtime.stop()
  }

  @Test(arguments: [ArrivalLocalDisposition.notOnThisDevice, .onlyOnThisDevice, .syncOff])
  func durableLocalDispositionsKeepCloudEntriesAndPreventPlacement(_ mark: ArrivalLocalDisposition) async throws {
    let f = try await fixture(includeProgram: false); defer { f.remove() }
    let entry = try #require(try await f.capture("ai-settings").first)
    f.memory.edit { $0.mark = mark }
    try await f.select([entry])
    await #expect(throws: AI.Failure.notReady) { try await f.runtime.stage(entry: entry) }
    #expect(f.memory.read(\.settingsCommits) == 0 && f.memory.read(\.known) == [entry])
    await f.runtime.stop()
  }

  @Test func sharedSessionRowsKeepFailedAgentStartedAndOlderNamesInOrder() throws {
    let canonical: [App.SessionRow] = [
      .init(id: "old", name: "Older chat", type: .chat), .init(id: "failed", name: "Failed agent job", type: .terminal),
      .init(id: "agent-started", name: "Agent work", type: .chat)
    ]
    let input: [NativeRPCValue] = [.object([.init("id", .string("failed")), .init("name", .string("wrong")),
      .init("status", .string("failed")), .init("pid", .number(73))])]
    let projected = try NativeArrivalW4AIRows.rpc(input, authoritative: canonical)
    #expect(projected.map { $0["id"].string } == ["old", "failed", "agent-started"])
    #expect(projected.map { $0["name"].string } == canonical.map(\.name))
    #expect(projected[1]["status"].string == "failed" && projected[1]["pid"].number == 73)
    #expect(input.count == 1 && input[0]["name"].string == "wrong")
  }

  @Test func cloudRowsRetainMoveAndFailureMetadataAndDoNotInventOtherMachines() throws {
    var existing = BackendCloudSessionsRead.Row(ref: "cloud-ref", name: "stale", lastUsedAt: 123,
      project: nil, ai: "codex", kind: "terminal", status: "failed", machineName: "Synthetic peer", machineOn: false,
      sessionId: "stable-row")
    existing.move = .init(id: "move", to: "new", toName: "Synthetic new", from: "old", fromName: "Synthetic old", at: 5)
    let canonical: [App.SessionRow] = [.init(id: "older", name: "Older", type: .chat),
      .init(id: "stable-row", name: "Preserved name", type: .terminal)]
    let all = try NativeArrivalW4AIRows.cloud([existing], authoritative: canonical, othersOnly: false)
    let others = try NativeArrivalW4AIRows.cloud([existing], authoritative: canonical, othersOnly: true)
    #expect(all.map(\.name) == ["Older", "Preserved name"])
    #expect(all[1].move == existing.move && all[1].status == "failed" && all[1].ref == "cloud-ref")
    #expect(others.count == 1 && others[0].ref == "cloud-ref")
  }

  @Test func olderAccountStopCannotClearTheNewAccountPresentationBinding() async throws {
    let f = try await fixture(includeSettings: false); defer { f.remove() }
    f.memory.edit {
      $0.rows = [.init(id: "kept", name: "Current binding name", type: .chat)]
      $0.inspection = .deviceBoundRotatingSignIn
    }
    try await f.select(try await f.capture("ai-programs"))
    let first = NativeArrivalW4AIPresentation(report: { _ in Issue.record("Unexpected projection error") })
    let second = NativeArrivalW4AIPresentation(report: { _ in Issue.record("Unexpected projection error") })
    first.attach()
    second.attach()
    second.update(await f.runtime.snapshot(), lifetime: f.lifetime)
    first.detach()
    let input = BackendCloudSessionsRead.Row(ref: "kept", name: "Kept", lastUsedAt: 1, project: nil, ai: nil,
      machineName: "Synthetic", machineOn: false)
    #expect(NativeArrivalWavePresentation.shared.accountSessionRows([input], false).first?.name == "Current binding name")
    #expect(NativeArrivalWavePresentation.shared.signIns().map(\.provider) == ["codex"])
    #expect(second.problem == nil)
    second.detach()
    await f.runtime.stop()
  }

  @Test func whatsAppHandoverHoldsOneReaderAndPreservesOriginalState() async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    let original = Self.whatsapp()
    try addAppSource(f, whatsapp: [.init(record: original)])
    let entry = try #require(try await f.capture("app-chats").first)
    try await f.select([entry])
    _ = try await f.commit(entry)
    let arrived = try #require(f.memory.read(\.whatsapp))
    #expect(arrived.offset == original.offset && arrived.sending == original.sending)
    #expect(arrived.creator == original.creator && arrived.keyID == original.keyID)
    #expect(arrived.receiver.sameTarget(.session(id: "arrived-local-session", name: "Original session name")))
    #expect(f.memory.read(\.readerCount) == 1 && f.memory.read(\.handoffs) == 1 && !f.memory.read(\.moveHeld))
    await f.runtime.stop()
  }

  @Test func newerWhatsAppReceiverChoiceSurvivesAnOldArrivingChat() async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    let original = Self.whatsapp()
    var newer = original
    newer.receiver = .session(id: "newer-choice", name: "Newer choice")
    newer.offset = 990
    f.memory.edit { $0.whatsapp = newer; $0.newerWhatsAppChoice = true }
    try addAppSource(f, whatsapp: [.init(record: original)])
    let entry = try #require(try await f.capture("app-chats").first)
    try await f.select([entry])
    _ = try await f.commit(entry)
    #expect(f.memory.read(\.whatsapp) == newer && f.memory.read(\.handoffs) == 0)
    await f.runtime.stop()
  }

  @Test func whatsAppReadPositionRegressionIsNotAPlacementReceipt() async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    try addAppSource(f, whatsapp: [.init(record: Self.whatsapp())])
    let entry = try #require(try await f.capture("app-chats").first)
    try await f.select([entry])
    f.memory.edit { $0.wrongWhatsAppReadback = true }
    await #expect(throws: App.Failure.ownerVerification) { _ = try await f.commit(entry) }
    #expect(!f.memory.read(\.moveHeld))
    await f.runtime.stop()
  }

  @Test(arguments: [false, true])
  func whatsAppCancellationUnderMoveOwnershipNeverStartsASecondReader(_ stopOnly: Bool) async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false, suspendMove: true); defer { f.remove() }
    try addAppSource(f, whatsapp: [.init(record: Self.whatsapp())])
    let entry = try #require(try await f.capture("app-chats").first)
    try await f.select([entry])
    let work = Task { try await f.commit(entry) }
    let suspension = try #require(f.suspension)
    await suspension.started()
    if stopOnly { await f.runtime.stop() } else { f.lifetime.invalidate() }
    await suspension.release()
    await #expect(throws: CancellationError.self) { _ = try await work.value }
    #expect(f.memory.read(\.readerCount) == 0 && f.memory.read(\.handoffs) == 0 && !f.memory.read(\.moveHeld))
    await f.runtime.stop()
  }

  @Test func sourceEventsUseTheCommonCoalescerAndStopCancelsOneObservation() async throws {
    let f = try await fixture(includeSettings: false, includeProgram: false); defer { f.remove() }
    try await f.select([])
    try await f.runtime.start()
    try await f.runtime.start()
    f.memory.edit { $0.lifecycle = [.sourceChanged("chats"), .sourceChanged("memory")] }
    try await f.runtime.event("owner.changed")
    #expect(f.memory.read(\.changes) == ["chats", "memory"])
    #expect(f.memory.read(\.observeCount) == 1)
    await f.runtime.stop()
    await f.runtime.stop()
    #expect(f.memory.read(\.cancelCount) == 1 && f.memory.read(\.eventContinuation) == nil)
    await #expect(throws: CancellationError.self) { try await f.runtime.event("owner.changed") }
  }

  @Test func boundedReadsRejectOversizeAndEarlyEOF() async throws {
    let f = try await fixture(); defer { f.remove() }
    let entry = try #require(try await f.capture("ai-settings").first)
    let data = try await f.runtime.read(entry: entry, offset: .zero, maximumBytes: 9)
    #expect(data.count == 9)
    await #expect(throws: AI.Failure.invalidEntry) {
      _ = try await f.runtime.read(entry: entry, offset: .zero, maximumBytes: CloudArrivalBundle.readBufferBytes + 1)
    }
    f.memory.edit { $0.payloads[entry.recordId] = Data() }
    await #expect(throws: AI.Failure.incompleteSource) {
      _ = try await f.runtime.read(entry: entry, offset: .zero, maximumBytes: 9)
    }
    await f.runtime.stop()
  }
}
