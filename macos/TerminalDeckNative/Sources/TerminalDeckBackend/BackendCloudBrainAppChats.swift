import Foundation
import TerminalDeckNativeCore

/// I20 — app chat history, attachments and unsent drafts.
///
/// - `D/session-chats/<tab>/{chat.json,chat-*.json,job.json,composer-settings.json,media/**}` (BackendSessionChats,
///   NativeCompositionSessionChats): create-only for a tab folder file that does not exist; a live tab's open chat is
///   never written (its file exists, so a different incoming version is kept beside it as a conflict).
/// - `<hoot>/{chat.json,chat-*.json,media/**}` (BackendHootChatStore): same create-only rule.
/// - `D/session-chats/delivery-requests/**`, `D/chat-outgoing/**`: unsent drafts. Uploaded and kept readable, never
///   placed where a delivery queue could send them (archive-only).
/// - `D/copilot/**`: legacy read-old folder. Uploaded and kept readable, never placed live (archive-only).
///
/// Runtime fields are neutralised in the file placed locally; the raw bytes stay unchanged in Cloud and in the archive
/// (S11). Chat files: `queuedMessages` (would send automatically), `busy`, `foreground`, `pid`, `processPID`, `hostPID`,
/// `socket`, `socketPath`, `running`, `cliStatus`, `lease`, `leaseId`. Team-chat `job.json` additionally drops
/// `resumeInput` (launch input of another Mac), `interruptedAt` (would offer Resume), `turnID` and `cursor`.
public enum BackendCloudBrainAppChats {
    public static let chatRuntimeKeys: Set<String> = ["queuedMessages", "busy", "foreground", "pid", "processPID", "hostPID", "socket", "socketPath",
                                                      "running", "cliStatus", "lease", "leaseId"]
    public static let jobRuntimeKeys: Set<String> = ["resumeInput", "interruptedAt", "turnID", "cursor"]
    // Bulk links remain inert until composition; the legacy path still cannot place them.
    public static let notBuilt = ["Conversation links (app session, provider conversation and project folder) are not built yet."]

    public static func adapter(dataRoot: URL, hootRoot: URL, deviceId: String, stateRoot: URL) throws -> BackendCloudBrainFiles {
        return try BackendCloudBrainFiles(inventoryRow: "I20", deviceId: deviceId, stateRoot: stateRoot,
            sources: sources(dataRoot: dataRoot, hootRoot: hootRoot), pendingCategories: notBuilt)
    }

    /// Shared, exhaustive owner roots for legacy and bulk capture. Construction does no disk work.
    public static func sources(dataRoot: URL, hootRoot: URL) -> [BackendCloudBrainFilesSource] {
        let chats = dataRoot.appendingPathComponent("session-chats", isDirectory: true)
        let neutral: @Sendable (String, Data) throws -> Data = { relative, bytes in try neutralise(relative, bytes) }
        let sources = [
            BackendCloudBrainFilesSource(
                sourceId: "session-chats", root: chats,
                include: ["*/chat.json", "*/chat-*.json", "*/job.json", "*/composer-settings.json", "*/composer-draft.json", "*/media/**",
                          "*/new-engine/chat.json", "*/new-engine/chat-*.json", "*/new-engine/job.json",
                          "*/new-engine/composer-settings.json", "*/new-engine/composer-draft.json", "*/new-engine/media/**", "*/new-engine/active",
                          "*/chat*.json.pre-media", "*/new-engine/chat*.json.pre-media"],
                exclude: ["delivery-requests/**"] + BackendCloudBrainFilesNames.locks, projection: .createOnly(transform: neutral)),
            BackendCloudBrainFilesSource(
                sourceId: "hoot-chat", root: hootRoot, include: ["chat.json", "chat-*.json", "chat*.json.pre-media", "media/**", "screenshots/**"], exclude: BackendCloudBrainFilesNames.locks, localOnlyRemovals: ["screenshots/**"], leanParts: ["screenshots/**"],
                projection: .createOnly(transform: neutral)),
            BackendCloudBrainFilesSource(
                sourceId: "drafts/delivery", root: chats.appendingPathComponent("delivery-requests", isDirectory: true), include: ["**"],
                exclude: BackendCloudBrainFilesNames.locks, projection: .archiveOnly("An unsent message; kept readable and never sent from another device.")),
            BackendCloudBrainFilesSource(
                sourceId: "drafts/outgoing", root: dataRoot.appendingPathComponent("chat-outgoing", isDirectory: true), include: ["**"],
                exclude: BackendCloudBrainFilesNames.locks, projection: .archiveOnly("An unsent message; kept readable and never sent from another device.")),
            BackendCloudBrainFilesSource(
                sourceId: "legacy-copilot", root: dataRoot.appendingPathComponent("copilot", isDirectory: true), include: ["**"],
                exclude: BackendCloudBrainFilesNames.locks, projection: .archiveOnly("The old Hoot folder; kept readable."))
        ]
        // Task and WhatsApp conversations have their own kept folders (BackendHootJoinAssembly).
        return sources + [
            .init(sourceId: "project-logos", root: dataRoot.appendingPathComponent("project-logos"),
                include: ["*"], exclude: BackendCloudBrainFilesNames.locks, localOnlyRemovals: ["*"], leanParts: ["*"],
                projection: .createOnly(transform: nil)),
            .init(sourceId: "browser-screenshots", root: dataRoot.appendingPathComponent("browser-screenshots"),
                include: ["**"], exclude: BackendCloudBrainFilesNames.locks, localOnlyRemovals: ["**"], leanParts: ["**"],
                projection: .createOnly(transform: nil)),
            .init(sourceId: "hoot-tasks", root: dataRoot.appendingPathComponent("hoot-tasks"),
                include: ["*/chat*.json", "*/chat*.json.pre-media", "*/media/**"],
                exclude: BackendCloudBrainFilesNames.locks, projection: .createOnly(transform: neutral)),
            .init(sourceId: "hoot-lasting", root: dataRoot.appendingPathComponent("hoot-lasting"),
                include: ["*/chat*.json", "*/chat*.json.pre-media", "*/media/**"],
                exclude: BackendCloudBrainFilesNames.locks, projection: .createOnly(transform: neutral)),
            .init(sourceId: "native-drafts", root: dataRoot.appendingPathComponent("chat-drafts"),
                include: ["*/draft.json", "*/media/**"], exclude: BackendCloudBrainFilesNames.locks,
                projection: .createOnly(transform: { relative, bytes in
                    try nativeDraft(relative: relative, bytes: bytes, root: dataRoot.appendingPathComponent("chat-drafts"))
                }))
        ]
    }

    /// NativeChatOutbox owns this document. Only its attachment URL fields are rebased;
    /// raw conversation/draft text is untouched. Every arriving queue entry is held.
    public static func nativeDraft(relative: String, bytes: Data, root: URL) throws -> Data {
        let parts = relative.split(separator: "/").map(String.init)
        guard parts.count == 2, parts[1] == "draft.json" else { return bytes }
        var value = try NativeRPCValue.parseJSON(bytes, maximumBytes: max(bytes.count, 1))
        guard let id = value["id"].string, CloudSyncBytes.hash(Data(id.utf8)) == parts[0],
            value["saved"].fields != nil, let entries = value["saved"]["entries"].elements else { throw CloudFailure.invalidRequest }
        func draft(_ value: NativeRPCValue) throws -> NativeRPCValue {
            guard !value.isNullish else { return value }
            guard let attachments = value["attachments"].elements else { throw CloudFailure.invalidRequest }
            let prefix = "/chat-drafts/" + parts[0] + "/media/"
            return try value.setting("attachments", .array(attachments.map { attachment in
                guard let text = attachment["url"].string, let source = URL(string: text), source.isFileURL,
                    let cut = source.path.range(of: prefix, options: .backwards) else { throw CloudFailure.invalidRequest }
                let suffix = String(source.path[cut.upperBound...])
                guard BackendCloudBrainFilesSource.safeRelative(suffix) else { throw CloudFailure.invalidRequest }
                return attachment.setting("url", .string(root.appendingPathComponent(parts[0] + "/media/" + suffix).absoluteString))
            }))
        }
        var saved = value["saved"]
        if !saved["draft"].isNullish { saved = try saved.setting("draft", draft(saved["draft"])) }
        saved = try saved.setting("entries", .array(entries.map { entry in
            try entry.setting("draft", draft(entry["draft"]))
                .setting("held", .bool(true))
                .setting("problem", .string("Kept from another Mac. Send when you are ready."))
        }))
        value = value.setting("saved", saved)
        return try value.encodedJSON()
    }

    /// Only process/continuation fields change in the local projection; raw bytes remain retained.
    public static func neutralise(_ relative: String, _ bytes: Data) throws -> Data {
        guard relative.hasSuffix(".json"), !relative.contains("/media/"), !relative.hasPrefix("media/") else { return bytes }
        guard let value = try? NativeRPCValue.parseJSON(bytes, maximumBytes: max(bytes.count, 1)), let fields = value.fields else { return bytes }
        let name = (relative as NSString).lastPathComponent
        let conversation = name.hasPrefix("chat") && value["conversationId"].string != nil && value["events"].elements != nil
        var drop = name == "job.json" ? chatRuntimeKeys.union(jobRuntimeKeys) : chatRuntimeKeys
        if conversation { drop.formUnion(["sessionId", "contextKey", "claudeResumeAt", "forkHistoryPrefix", "contextReading"]) }
        let kept = fields.filter { !drop.contains($0.key) }
        guard conversation || kept.count != fields.count else { return bytes }
        var projected = NativeRPCValue.object(kept)
        if conversation {
            projected = projected.setting("cloudHistoryInert", .bool(true))
            if value["events"].elements?.isEmpty == false, value["handover"].isNullish {
                projected = projected.setting("handover", .string("account"))
            }
        }
        return try projected.encodedJSON()
    }

}

extension BackendCloudBrainAppChats {
  public enum ArrivalFailure: Error, Equatable, Sendable {
    case ownerUnavailable, knowledgeUnavailable, invalidBinding, incompleteInventory, originalUnavailable
    case changedOriginal, invalidRange, staleCapture, busy
  }

  /// A closed registration cut. An explicit empty I07 supplier is different from no supplier.
  /// Only the native assembly with the actual registry/owners can create this cut.
  public struct ArrivalRoots: Sendable {
    public let roots: [BackendArrivalAppChats.Root]
    public let sourceIds: Set<String>
    public let hootRoot: URL
    /// The same declarations used by the owner's walk, independent of capture policy.
    public func owns(_ file: URL) -> Bool {
      roots.contains { root in
        let prefix = root.source.root.standardizedFileURL.path + "/"
        guard file.path.hasPrefix(prefix) else { return false }
        return root.source.included(String(file.path.dropFirst(prefix.count)))
      }
    }
    fileprivate init(roots: [BackendArrivalAppChats.Root], hootRoot: URL) {
      self.roots = roots
      sourceIds = Set(roots.map { $0.source.sourceId })
      self.hootRoot = hootRoot
    }
  }

  public static func arrivalRoots(dataRoot: URL, hootRoot: URL, projects: [BackendCloudBrainProjectRoot],
    providerKnowledge: [BackendArrivalAppChats.Root]?,
    resolveProject: @escaping @Sendable (String, String) async -> URL?,
    identify: @escaping @Sendable (BackendArrivalAppChats.Owner, String, String) async throws -> BackendArrivalAppChats.Identity
  ) throws -> ArrivalRoots {
    guard let providerKnowledge else { throw ArrivalFailure.knowledgeUnavailable }
    guard dataRoot.isFileURL, hootRoot.isFileURL,
      providerKnowledge.allSatisfy({ $0.owner == .providerKnowledge }) else { throw ArrivalFailure.invalidBinding }
    var roots: [BackendArrivalAppChats.Root] = []
    for source in sources(dataRoot: dataRoot, hootRoot: hootRoot) {
      let owner: BackendArrivalAppChats.Owner = source.sourceId == "hoot-chat" ? .hoot : .app
      let strict = arrivalRequiredSource(source)
      roots.append(.init(owner: owner, source: strict,
        identify: { try await identify(owner, strict.sourceId, $0) }))
    }
    roots += try BackendCloudBrainFlow.arrivalRoots(dataRoot: dataRoot, hootRoot: hootRoot,
      projects: projects, resolveProject: resolveProject, identify: identify)
    roots += providerKnowledge.map { root in
      .init(owner: .providerKnowledge, source: arrivalRequiredSource(root.source), identify: root.identify)
    }
    let ids = roots.map { $0.source.sourceId }
    guard Set(ids).count == ids.count, ids.allSatisfy(BackendCloudBrainFilesSource.validSourceId) else {
      throw ArrivalFailure.invalidBinding
    }
    return .init(roots: roots, hootRoot: hootRoot)
  }

  /// Full custody: no executable filter. The owner's own `optional` stays: a root never created under an
  /// existing parent is an explicit true zero; an unreachable parent or unreadable root stays incomplete.
  /// Absence never supplies delete intent (BackendArrivalAppChats.capture keeps known heads).
  static func arrivalRequiredSource(_ source: BackendCloudBrainFilesSource) -> BackendCloudBrainFilesSource {
    .init(sourceId: source.sourceId, root: source.root, include: source.include, exclude: source.exclude, localOnlyRemovals: source.localOnlyRemovals,
      excludeExecutables: false, binaryBlockedReason: source.binaryBlockedReason, optional: source.optional,
      projection: source.projection, project: source.project, modifiedAt: source.modifiedAt)
  }

  /// Owner dependencies, supplied once by the retained native graph. `original` must admit a
  /// genuinely new local file durably in that owner's keeper, or return its authentic imported
  /// revision. A timestamp/path-derived revision or a display-message reconstruction is invalid.
  public struct ArrivalCaptureOwners: Sendable {
    public typealias Store = @Sendable (BackendArrivalAppChats.Source, String, BackendArrivalAppChats.Raw,
      Int64, Int, String) async throws -> ArrivalSlice
    public let roots: ArrivalRoots
    public let paths: BackendArrivalPaths
    public let brainEpoch: Int
    public let previous: @Sendable () async throws -> [BackendArrivalAppChats.Record]
    public let original: @Sendable (BackendArrivalAppChats.Source) async throws -> BackendArrivalChats.Original
    public let disposition: @Sendable (String) async throws -> BackendArrivalChats.CaptureDisposition
    public let store: Store
    public let keeper: any BackendArrivalRawChatKeeping

    public init(roots: ArrivalRoots, paths: BackendArrivalPaths, brainEpoch: Int,
      previous: @escaping @Sendable () async throws -> [BackendArrivalAppChats.Record],
      original: @escaping @Sendable (BackendArrivalAppChats.Source) async throws -> BackendArrivalChats.Original,
      disposition: @escaping @Sendable (String) async throws -> BackendArrivalChats.CaptureDisposition,
      store: @escaping Store, keeper: any BackendArrivalRawChatKeeping) {
      self.roots = roots
      self.paths = paths
      self.brainEpoch = brainEpoch
      self.previous = previous
      self.original = original
      self.disposition = disposition
      self.store = store
      self.keeper = keeper
    }
  }

  public static func arrivalCapture(context: BackendArrivalComposition.AttachmentContext,
    hoot: BackendHootChatStore, content: BackendArrivalOriginalContent) async throws -> BackendArrivalAppChats.CapturePorts {
    guard context.capabilities.enabled, context.capabilities.storageEntitled else { throw ArrivalFailure.ownerUnavailable }
    try await context.check()
    // g53 constructs these once. No per-factory content/cache or account fallback is permitted.
    guard try await context.engine.arrivalContent() === content else { throw ArrivalFailure.invalidBinding }
    let owner = try await hoot.arrivalCaptureOwner(subject: context.subject, lifetime: context.lifetime)
    guard await owner.brainEpoch == context.capabilities.unlock.brainEpoch else { throw ArrivalFailure.invalidBinding }
    return try await owner.ports(content: content)
  }

  /// Metadata/range authority is independent of the lifetime of a visible Hoot process. Detach
  /// cancels only this attachment's captures; it never calls Hoot.stop or stops a session.
  public actor ArrivalCaptureOwner {
    public let subject: String
    public let lifetime: CloudArrivalWriteLifetime
    public let brainEpoch: Int
    private let owners: ArrivalCaptureOwners
    private let authority: BackendArrivalW4AI.Authority
    private let active = CloudArrivalWriteLifetime()
    private let validateHoot: @Sendable () async throws -> Void
    private var content: BackendArrivalOriginalContent?
    typealias Retain = @Sendable (ArrivalEntry, BackendArrivalChats.Raw) async throws -> ArrivalPinnedRangeStage.Original
    private var retain: Retain?
    private var pending: (UUID, Task<Cut, Error>)?
    private var cut: Cut?
    private var stopped = false

    struct Cut: Sendable {
      let inventory: BackendArrivalAppChats.Inventory
      let records: [String: BackendArrivalAppChats.Record]
      let facts: [BackendArrivalDelegatedEvidence.Fact]
    }

    init(owners: ArrivalCaptureOwners, authority: BackendArrivalW4AI.Authority,
      validateHoot: @escaping @Sendable () async throws -> Void) {
      self.owners = owners
      brainEpoch = owners.brainEpoch
      self.authority = authority
      subject = authority.subject
      lifetime = authority.lifetime
      self.validateHoot = validateHoot
    }

    private func check() async throws {
      try Task.checkCancellation()
      try active.check()
      try await authority.check()
      try active.check()
      guard !stopped else { throw CancellationError() }
    }

    public func ownershipRoots() async throws -> (roots: ArrivalRoots, check: @Sendable () throws -> Void) {
      try await check()
      let authority = authority, active = active
      return (owners.roots, { try authority.checkSynchronous(); try active.check() })
    }

    func ports(content: BackendArrivalOriginalContent) async throws -> BackendArrivalAppChats.CapturePorts {
      try await check()
      if let current = self.content, current !== content { throw ArrivalFailure.invalidBinding }
      self.content = content
      return try await ports(retain: { entry, raw in
        try await content.retain(entry: entry, read: { offset, count in
          try Task.checkCancellation()
          guard try raw.unchanged() else { throw ArrivalFailure.changedOriginal }
          return try raw.read(offset, count)
        })
      })
    }

    // Internal injected content port permits scratch-owner tests without any keychain/service.
    // The public factory above always binds G05 from this exact Engine.
    func ports(retain: @escaping Retain) async throws -> BackendArrivalAppChats.CapturePorts {
      try await check()
      guard pending == nil else { throw ArrivalFailure.busy }
      self.retain = retain
      return .init(paths: owners.paths, sourceIds: owners.roots.sourceIds,
        inventory: { try await self.inventory() },
        disposition: { id in try await self.disposition(id) },
        store: { source, version, raw, offset, length, hash in
          try await self.slice(source: source, version: version, raw: raw, offset: offset, length: length, hash: hash)
        })
    }

    private func disposition(_ id: String) async throws -> BackendArrivalChats.CaptureDisposition {
      try await check()
      let result = try await owners.disposition(id)
      try await check()
      return result
    }

    private func inventory() async throws -> BackendArrivalAppChats.Inventory {
      try await check()
      guard let retain else { throw ArrivalFailure.ownerUnavailable }
      guard pending == nil else { throw ArrivalFailure.busy }
      cut = nil
      let id = UUID()
      let scope = BackendArrivalW3Keys.MutationAuthority(account: lifetime, attachment: active)
      let work = Task {
        try await BackendArrivalW3Keys.$mutationAuthority.withValue(scope) {
          try await self.authority.call { try await self.capture(retain: retain) }
        }
      }
      pending = (id, work)
      defer { if pending?.0 == id { pending = nil } }
      return try await withTaskCancellationHandler(operation: {
        let result = try await work.value
        try await check()
        guard pending?.0 == id else { throw CancellationError() }
        cut = result
        return result.inventory
      }, onCancel: { work.cancel() })
    }

    private func capture(retain: @escaping Retain) async throws -> Cut {
      try await check()
      guard brainEpoch > 0 else { throw ArrivalFailure.invalidBinding }
      try await validateHoot()
      let observed = try await BackendArrivalAppChats.inventory(owners.roots.roots)
      guard observed.complete, observed.enumerated == owners.roots.sourceIds else { throw ArrivalFailure.incompleteInventory }
      var sources: [BackendArrivalAppChats.Source] = []
      for source in observed.sources {
        try await check()
        // Marks are consulted before reading any content or asking an owner to admit a revision.
        switch try await disposition(source.identity.recordId) {
        case .active: break
        case .keepPublished, .withheld: continue
        }
        let original = try await owners.original(source)
        try await check()
        guard original.byteLength == source.length else { throw ArrivalFailure.changedOriginal }
        sources.append(.init(owner: source.owner, sourceId: source.sourceId, relative: source.relative,
          identity: source.identity, length: source.length, modifiedAt: original.modifiedAt,
          original: original, open: source.open))
      }
      let previous = try await owners.previous()
      let bySource = Dictionary(uniqueKeysWithValues: owners.roots.roots.map { ($0.source.sourceId, $0.owner) })
      guard previous.allSatisfy({ bySource[$0.sourceId] == $0.owner }) else { throw ArrivalFailure.invalidBinding }
      try await check()
      let current = BackendArrivalAppChats.Inventory(sources: sources, enumerated: observed.enumerated, complete: true)
      let capturePorts = BackendArrivalAppChats.CapturePorts(paths: owners.paths, sourceIds: owners.roots.sourceIds,
        inventory: { current }, disposition: { id in try await self.disposition(id) },
        store: { source, version, raw, offset, length, hash in
          try await self.check()
          let result = try await self.owners.store(source, version, raw, offset, length, hash)
          try await self.check()
          return result
        })
      let snapshot = try await BackendArrivalAppChats.capture(previous: previous, by: authority.deviceId,
        keyEpoch: brainEpoch, ports: capturePorts)
      guard snapshot.complete, snapshot.waiting.isEmpty else { throw ArrivalFailure.incompleteInventory }
      let records = Dictionary(uniqueKeysWithValues: snapshot.records.map { ($0.identity.recordId, $0) })
      for source in sources {
        try await check()
        guard let record = records[source.identity.recordId], record.original == source.original else {
          throw ArrivalFailure.changedOriginal
        }
        let raw = try source.open()
        let entry = try record.entry()
        // Include zero-length files: CapturePorts.store is never called for those.
        let retained = try await retain(entry, raw)
        try await check()
        try Self.validate(retained, entry: entry)
        guard try raw.unchanged() else { throw ArrivalFailure.changedOriginal }
        try await owners.keeper.retainOriginal(entry, original: retained)
        try await check()
      }
      try await validateHoot()
      try await check()
      let facts = try Self.evidence(roots: owners.roots, records: records)
      return Cut(inventory: current, records: records, facts: facts)
    }

    /// The outer retained W4 capture reuses the exact durable slice; it never reseals bytes or
    /// substitutes a second sender. Reject stale source identity even when lengths happen to match.
    private func slice(source: BackendArrivalAppChats.Source, version: String, raw: BackendArrivalAppChats.Raw,
      offset: Int64, length: Int, hash: String) async throws -> ArrivalSlice {
      try await check()
      guard let record = cut?.records[source.identity.recordId], record.identity == source.identity,
        record.owner == source.owner, record.sourceId == source.sourceId, record.relative == source.relative,
        record.versionId == version, record.original == source.original, raw.length == record.rawBytes.value,
        try raw.unchanged(), let range = record.ranges.first(where: { $0.offset == offset && $0.length == length && $0.sha256 == hash }) else {
        throw ArrivalFailure.staleCapture
      }
      return range.slice
    }

    static func validate(_ original: ArrivalPinnedRangeStage.Original, entry: ArrivalEntry) throws {
      guard original.sourceId == entry.recordId, original.originalId == entry.versionId,
        original.rawBytes == entry.rawBytes.value, original.rawSha256 == entry.rawSha256,
        original.storageClass == entry.storageClass, original.keyEpoch == entry.keyEpoch else {
        throw ArrivalFailure.changedOriginal
      }
    }

    private static func evidence(roots: ArrivalRoots,
      records: [String: BackendArrivalAppChats.Record]) throws -> [BackendArrivalDelegatedEvidence.Fact] {
      var facts: [BackendArrivalDelegatedEvidence.Fact] = []
      for root in roots.roots {
        let local = records.values.filter { $0.sourceId == root.source.sourceId }
        let partitions = Dictionary(grouping: local, by: { $0.identity.projectId })
        let projects: [String?] = partitions.isEmpty ? [nil] : Array(partitions.keys)
        for project in projects {
          let values = partitions[project] ?? []
          let entries = try values.map { try $0.entry() }.sorted { $0.recordId < $1.recordId }
          var total: Int64 = 0
          for entry in entries {
            let sum = total.addingReportingOverflow(entry.rawBytes.value)
            guard !sum.overflow else { throw ArrivalFailure.invalidRange }
            total = sum.partialValue
          }
          facts.append(.init(sourceId: root.source.sourceId, kind: root.owner == .app || root.owner == .hoot ? "app-chats" : "memory",
            projectId: project, coverage: .complete(items: Int64(entries.count), bytes: total,
              root: CloudSyncBytes.hash(try CloudWire.canonical(entries)))))
        }
      }
      try BackendArrivalDelegatedEvidence.validate(facts, expectedSourceIds: roots.sourceIds)
      return facts
    }

    public func arrivalEvidence() async throws -> [BackendArrivalDelegatedEvidence.Fact] {
      try await check()
      guard let cut else { throw ArrivalFailure.incompleteInventory }
      return cut.facts
    }

    public func stop() async {
      guard !stopped else { return }
      stopped = true
      active.invalidate()
      cut = nil
      let work = pending?.1
      pending = nil
      work?.cancel()
      _ = await work?.result
      content = nil
      retain = nil
    }
  }
}
