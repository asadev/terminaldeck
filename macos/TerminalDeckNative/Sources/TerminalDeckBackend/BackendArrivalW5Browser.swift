import CryptoKit
import Foundation
import TerminalDeckNativeCore

/// Account-scoped glue over the existing browser, login and history adapters. This owns no
/// browser database, keeper, key store, device directory, transfer pump or global deletion marks.
public actor BackendArrivalW5Browser: ArrivalSourcePort, ArrivalPlacementPort {
  @TaskLocal public static var mutationAuthority: Authority?
  @TaskLocal public static var importedEntry: ArrivalEntry?

  public nonisolated static let kinds: Set<String> = ["browser", "browser-logins", "app-history"]

  public enum Failure: Error, Equatable, Sendable {
    case ownerBindingsUnavailable, invalidEntry, incompleteContent, busy, sourceObservation, cleanup
  }

  /// A writer must call withMutation INSIDE its actual edit/keeper lease, after its last await.
  /// The account's original lifetime and this attachment's revocation both surround the commit.
  public final class Authority: Sendable {
    public let lifetime: CloudArrivalWriteLifetime
    let attached: CloudArrivalWriteLifetime
    private let current: @Sendable () async throws -> Void

    public init(lifetime: CloudArrivalWriteLifetime, current: @escaping @Sendable () async throws -> Void) {
      self.lifetime = lifetime
      self.attached = CloudArrivalWriteLifetime()
      self.current = current
    }
    public init(lifetime: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime,
      current: @escaping @Sendable () async throws -> Void) {
      self.lifetime = lifetime; self.attached = attachment; self.current = current
    }

    public func check() async throws {
      try attached.check()
      try lifetime.check()
      try await current()
      try lifetime.check()
      try attached.check()
    }

    public func withMutation<T>(_ operation: () throws -> T) throws -> T {
      if let secret = BackendArrivalW3Keys.mutationAuthority {
        guard secret.account === lifetime else { throw CancellationError() }
        if secret.attachment === attached { return try BackendArrivalW3Keys.withCurrentOwnerMutation(operation) }
        return try BackendArrivalW3Keys.withCurrentOwnerMutation { try attached.withMutation(operation) }
      }
      return try lifetime.withMutation { try attached.withMutation(operation) }
    }

    public var keeperLease: BackendArrivalW8Delete.Lease { .init(account: lifetime, attachment: attached) }
    public var backgroundFence: BackendArrivalW6Background.Fence {
      .init(account: lifetime, local: attached, current: { try await self.check() })
    }
    public func invalidate() { attached.invalidate() }
    fileprivate func detach() { invalidate() }

    fileprivate func call<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
      try await check()
      let value = try await BackendArrivalW5Browser.$mutationAuthority.withValue(self) {
        try await BackendArrivalW3Keys.$mutationAuthority.withValue(BackendArrivalW3Keys.mutationAuthority
          ?? .init(account: lifetime, attachment: attached)) {
          try await CloudArrivalWriteLifetime.$current.withValue(lifetime, operation: operation)
        }
      }
      try await check()
      return value
    }
  }

  /// Used at the transitive browser/password writer's final synchronous commit, after admission.
  public static func withCurrentOwnerMutation<T>(_ operation: () throws -> T) throws -> T {
    if let authority = mutationAuthority { return try authority.withMutation(operation) }
    return try BackendArrivalW3Keys.withCurrentOwnerMutation(operation)
  }

  /// This cache accepts only the receiver's verified current catalog through Attachment.catalog.
  /// It is neither a second catalog publisher nor a source of Bin or retained-generation reads.
  public actor Published {
    private struct Partition: Hashable { let project: String? }
    private struct Version: Hashable { let kind: String; let project: String?; let record: String; let version: String }
    private struct Page { let generation: ArrivalCounter; let order: UInt64; let entries: [Version: ArrivalEntry] }
    private var pages: [Partition: Page] = [:]
    private var order: UInt64 = 0
    private var stopped = false

    public init() {}

    public func contains(_ entry: ArrivalEntry) -> Bool {
      guard !stopped else { return false }
      let scopes = pages.filter { $0.key.project == nil || $0.key.project == entry.projectId }
      return scopes.values.max(by: { $0.order < $1.order })?.entries[Self.key(entry)] == entry
    }

    public func accept(_ index: ArrivalVerifiedIndex) throws {
      try accept(entries: index.entries, projectId: index.projectId, generation: index.generation,
        complete: index.scanComplete)
    }

    // Internal for synthetic catalog fixtures. Production's only caller above takes a verified index.
    func accept(entries: [ArrivalEntry], projectId: String?, generation: ArrivalCounter, complete: Bool) throws {
      guard !stopped else { throw CancellationError() }
      guard complete else { throw ArrivalBrowserHistoryFailure.incompleteInventory }
      var rows: [Version: ArrivalEntry] = [:]
      for entry in entries where BackendArrivalW5Browser.kinds.contains(entry.kind) {
        try entry.validate()
        guard projectId == nil || entry.projectId == projectId,
          rows.updateValue(entry, forKey: Self.key(entry)) == nil else {
          throw Failure.invalidEntry
        }
      }
      let partition = Partition(project: projectId)
      if let previous = pages[partition] {
        guard generation.value >= previous.generation.value,
          generation != previous.generation || previous.entries == rows else { throw Failure.invalidEntry }
        if generation == previous.generation { return }
      }
      order &+= 1
      pages[partition] = Page(generation: generation, order: order, entries: rows)
    }

    public func stop() { stopped = true; pages.removeAll() }
    private static func key(_ entry: ArrivalEntry) -> Version {
      .init(kind: entry.kind, project: entry.projectId, record: entry.recordId, version: entry.versionId)
    }
  }

  /// File operations address pinned logical exports, never a supplied filesystem path. finish
  /// fsyncs a staged export; mergeRetaining installs it under the existing owner's writer lease.
  public struct Content: Sendable {
    public let stage: @Sendable (ArrivalEntry, Authority) async throws -> Void
    public let write: @Sendable (ArrivalEntry, ArrivalCounter, Data, Authority) async throws -> Void
    public let finish: @Sendable (ArrivalEntry, Authority) async throws -> Void
    public let abandon: @Sendable (ArrivalEntry) async throws -> Void

    public init(stage: @escaping @Sendable (ArrivalEntry, Authority) async throws -> Void,
      write: @escaping @Sendable (ArrivalEntry, ArrivalCounter, Data, Authority) async throws -> Void,
      finish: @escaping @Sendable (ArrivalEntry, Authority) async throws -> Void,
      abandon: @escaping @Sendable (ArrivalEntry) async throws -> Void) {
      self.stage = stage; self.write = write; self.finish = finish; self.abandon = abandon
    }
  }

  public struct ToolScope: Equatable, Sendable {
    public let kind: String
    public let projectId: String?
    public let profileId: String?
    public init(kind: String, projectId: String? = nil, profileId: String? = nil) {
      self.kind = kind; self.projectId = projectId; self.profileId = profileId
    }
  }

  public struct Counts: Sendable {
    public let items: ArrivalCounter
    public let bytes: ArrivalCounter
    public init(items: ArrivalCounter, bytes: ArrivalCounter) { self.items = items; self.bytes = bytes }
  }

  /// Resolve the serving caller's grants before reading scoped CURRENT counts. These ports do
  /// not receive ManualAccess, a retained generation or a Bin selector, including for retry.
  public struct ToolPorts: Sendable {
    public let scope: @Sendable (BackendMCPCallContext, ToolScope) async throws -> ToolScope
    public let currentCounts: @Sendable (BackendMCPCallContext, ToolScope) async throws -> Counts
    public init(scope: @escaping @Sendable (BackendMCPCallContext, ToolScope) async throws -> ToolScope,
      currentCounts: @escaping @Sendable (BackendMCPCallContext, ToolScope) async throws -> Counts) {
      self.scope = scope; self.currentCounts = currentCounts
    }
  }

  /// Suppliers are the actual existing owners. Their inventories include original revisions and
  /// explicit profile × type / category coverage. No default empty/successful supplier is provided.
  /// Mutation closures must use the supplied Authority under their OWN lease; preflight is insufficient.
  public struct Owners: Sendable {
    public let browser: BackendArrivalBrowser.Ports
    public let passwords: BackendArrivalBrowserPasswords.Ports
    public let history: BackendArrivalHistory.Ports
    public let content: Content
    public let manual: BackendArrivalComposition.ManualAccess
    public let tools: ToolPorts
    public let start: @Sendable () async throws -> Void
    public let changes: @Sendable () async throws -> AsyncThrowingStream<String, Error>
    public let changed: @Sendable (String) async -> Void
    public let event: @Sendable (String) async throws -> Void
    public let catalog: @Sendable (ArrivalVerifiedIndex, ArrivalReceiveResult?) async throws -> Void
    public let failure: @Sendable (Failure) async -> Void
    public let stop: @Sendable () async -> Void

    public init(browser: BackendArrivalBrowser.Ports, passwords: BackendArrivalBrowserPasswords.Ports,
      history: BackendArrivalHistory.Ports, content: Content, manual: BackendArrivalComposition.ManualAccess,
      tools: ToolPorts, start: @escaping @Sendable () async throws -> Void,
      changes: @escaping @Sendable () async throws -> AsyncThrowingStream<String, Error>,
      changed: @escaping @Sendable (String) async -> Void,
      event: @escaping @Sendable (String) async throws -> Void,
      catalog: @escaping @Sendable (ArrivalVerifiedIndex, ArrivalReceiveResult?) async throws -> Void,
      failure: @escaping @Sendable (Failure) async -> Void, stop: @escaping @Sendable () async -> Void) {
      self.browser = browser; self.passwords = passwords; self.history = history
      self.content = content; self.manual = manual; self.tools = tools
      self.start = start; self.changes = changes; self.changed = changed; self.event = event
      self.catalog = catalog; self.failure = failure; self.stop = stop
    }
  }

  private struct Key: Hashable {
    let kind: String
    let project: String?
    let record: String
    let version: String
    init(_ entry: ArrivalEntry) {
      kind = entry.kind; project = entry.projectId; record = entry.recordId; version = entry.versionId
    }
  }
  private struct Stage {
    let token = UUID()
    let entry: ArrivalEntry
    var offset: Int64 = 0
    var hash = SHA256()
    var busy = false
  }
  private let owners: Owners
  public nonisolated let authority: Authority
  public nonisolated let published: Published
  private let browser: BackendArrivalBrowser
  private let passwords: BackendArrivalBrowserPasswords
  private let history: BackendArrivalHistory
  private var staged: [Key: Stage] = [:]
  private var pinned: [Key: ArrivalEntry] = [:]
  private var observation: Task<Void, Never>?
  private var starting = false
  private var started = false
  private var stopped = false

  public init(owners: Owners, authority: Authority, published: Published = Published()) {
    self.owners = owners; self.authority = authority; self.published = published
    let b = owners.browser, p = owners.passwords, h = owners.history
    let authorize: @Sendable () async throws -> Void = { try await authority.check() }
    browser = BackendArrivalBrowser(ports: .init(inventory: b.inventory,
      authorize: { try await authorize(); try await b.authorize() }, localProfiles: b.localProfiles,
      requireProfile: b.requireProfile, disposition: b.disposition,
      isPublished: { await published.contains($0) }, readContent: b.readContent,
      mergeRetaining: { value in try await authority.call { try await b.mergeRetaining(value) } },
      verify: b.verify, removal: { value in try await authority.call { try await b.removal(value) } },
      locked: b.locked))
    passwords = BackendArrivalBrowserPasswords(ports: .init(store: p.store, inventory: p.inventory,
      authorize: { try await authorize(); try await p.authorize() }, disposition: p.disposition,
      isPublished: { await published.contains($0) },
      retainConflict: { value in try await authority.call { try await p.retainConflict(value) } },
      removal: { value in try await authority.call { try await p.removal(value) } },
      rememberOriginal: { value in try await authority.call { try await p.rememberOriginal(value) } },
      verifyOriginal: p.verifyOriginal, entryDisposition: p.entryDisposition))
    history = BackendArrivalHistory(ports: .init(inventory: h.inventory,
      authorize: { try await authorize(); try await h.authorize() }, disposition: h.disposition,
      isPublished: { await published.contains($0) }, filesVerified: h.filesVerified,
      mergeRetaining: { value in try await authority.call { try await h.mergeRetaining(value) } },
      verify: h.verify, removal: { value in try await authority.call { try await h.removal(value) } }))
  }

  public nonisolated func attachment() -> BackendArrivalComposition.Attachment {
    let manual = owners.manual
    return .init(id: "w5", sourceKinds: Self.kinds, placementKinds: Self.kinds,
      source: self, placement: self, disposition: { entry in
        guard Self.kinds.contains(entry.kind) else { return nil }
        return try await self.disposition(entry)
      }, start: { try await self.start() }, event: { try await self.event($0) },
      catalog: { try await self.catalog($0, result: $1) }, action: { action, _ in
        try await self.action(action)
      }, manual: .init(owners: { try await self.authority.call { try await manual.owners() } },
        contents: { try await self.authority.call { try await manual.contents() } },
        open: { id, version in try await self.authority.call { try await manual.open(id, version) } },
        useVersion: { id, version in try await self.authority.call { try await manual.useVersion(id, version) } }),
      tools: { try await self.definitions(access: $0) }, stop: { await self.stop() })
  }

  public func disposition(_ entry: ArrivalEntry) async throws -> ArrivalLocalDisposition {
    try await authority.check()
    let value: ArrivalLocalDisposition
    switch entry.kind {
    case BackendArrivalBrowser.kind: value = try await owners.browser.disposition(entry)
    case BackendArrivalBrowserPasswords.kind: value = try await owners.passwords.disposition(entry.recordId)
    case BackendArrivalHistory.kind: value = try await owners.history.disposition(entry)
    default: throw Failure.invalidEntry
    }
    try await authority.check()
    return value
  }

  public func snapshot(projectId: String?, kind: String) async throws -> ArrivalSourceSnapshot {
    try await authority.check()
    let entries: [ArrivalEntry]
    switch kind {
    case BackendArrivalBrowser.kind: entries = try await browser.capture().entries.filter { $0.projectId == projectId }
    case BackendArrivalBrowserPasswords.kind:
      guard projectId == nil else { throw Failure.invalidEntry }
      entries = try await passwords.capture().entries
    case BackendArrivalHistory.kind: entries = try await history.capture().entries.filter { $0.projectId == projectId }
    default: throw Failure.invalidEntry
    }
    try await authority.check()
    pinned = pinned.filter { $0.key.kind != kind || $0.key.project != projectId }
    for entry in entries { pinned[Key(entry)] = entry }
    let cursor = Cursor(entries: entries, authority: authority)
    return .init(scanComplete: true, entries: AsyncThrowingStream(unfolding: { try await cursor.next() }))
  }

  public func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) async throws -> Data {
    try await authority.check()
    guard entry.removed == nil, pinned[Key(entry)] == entry, maximumBytes > 0,
      try await disposition(entry) == .required else { throw Failure.invalidEntry }
    let maximum = min(maximumBytes, CloudArrivalBundle.readBufferBytes)
    let bytes: Data
    switch entry.kind {
    case BackendArrivalBrowser.kind: bytes = try await browser.read(entry: entry, offset: offset, maximumBytes: maximum)
    case BackendArrivalBrowserPasswords.kind: bytes = try await passwords.read(entry: entry, offset: offset, maximumBytes: maximum)
    case BackendArrivalHistory.kind: bytes = try await history.read(entry: entry, offset: offset, maximumBytes: maximum)
    default: throw Failure.invalidEntry
    }
    try await authority.check()
    guard try await disposition(entry) == .required else { throw ArrivalBrowserHistoryFailure.localCopySuppressed }
    return bytes
  }

  public func stage(entry: ArrivalEntry) async throws {
    try await authority.check()
    try validate(entry)
    guard entry.removed == nil, try await disposition(entry) == .required else { throw Failure.invalidEntry }
    let key = Key(entry)
    guard staged[key] == nil else { throw Failure.busy }
    var state = Stage(entry: entry)
    state.busy = true
    staged[key] = state
    do {
      if entry.path != nil { try await owners.content.stage(entry, authority) }
      try await authority.check()
      guard staged[key]?.token == state.token else { throw CancellationError() }
      staged[key]?.busy = false
    } catch {
      if entry.path != nil { await cleanup(entry) }
      if staged[key]?.token == state.token { staged[key] = nil }
      throw error
    }
  }

  public func write(entry: ArrivalEntry, offset: ArrivalCounter, bytes: Data) async throws {
    try await authority.check()
    let key = Key(entry)
    guard var state = staged[key], state.entry == entry, !state.busy else { throw Failure.busy }
    guard offset.value == state.offset, !bytes.isEmpty, bytes.count <= CloudArrivalBundle.readBufferBytes,
      Int64(bytes.count) <= entry.rawBytes.value - state.offset else { throw Failure.invalidEntry }
    state.busy = true; staged[key] = state
    defer { if staged[key]?.token == state.token { staged[key]?.busy = false } }
    guard try await disposition(entry) == .required else { throw ArrivalBrowserHistoryFailure.localCopySuppressed }
    if entry.path != nil { try await owners.content.write(entry, offset, bytes, authority) }
    try await authority.check()
    guard staged[key]?.token == state.token else { throw CancellationError() }
    state.hash.update(data: bytes)
    state.offset += Int64(bytes.count)
    state.busy = false; staged[key] = state
  }

  public func verifyAndCommit(entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
    try await authority.check()
    let key = Key(entry)
    guard var state = staged[key], state.entry == entry, !state.busy else { throw Failure.busy }
    guard state.offset == entry.rawBytes.value,
      state.hash.finalize().map({ String(format: "%02x", $0) }).joined() == entry.rawSha256 else { throw Failure.incompleteContent }
    state.busy = true; staged[key] = state
    defer { if staged[key]?.token == state.token { staged[key]?.busy = false } }
    guard try await disposition(entry) == .required else { throw ArrivalBrowserHistoryFailure.localCopySuppressed }
    if entry.path != nil { try await owners.content.finish(entry, authority) }
    let receipt = try await authority.call { [browser, passwords, history] in
      switch entry.kind {
      case BackendArrivalBrowser.kind: return try await browser.place(entry)
      case BackendArrivalBrowserPasswords.kind: return try await passwords.place(entry)
      case BackendArrivalHistory.kind: return try await history.place(entry)
      default: throw Failure.invalidEntry
      }
    }
    guard staged[key]?.token == state.token, receipt.recordId == entry.recordId,
      receipt.versionId == entry.versionId, receipt.rawSha256 == entry.rawSha256,
      receipt.normalizedSha256 == entry.normalizedSha256 else { throw ArrivalReceiveFailure.ownerVerification }
    staged[key] = nil
    return receipt
  }

  public func abandon(entry: ArrivalEntry) async throws {
    guard let state = staged[Key(entry)] else { return }
    guard state.entry == entry else { throw Failure.invalidEntry }
    guard !state.busy else { throw Failure.busy }
    staged[Key(entry)] = nil
    if entry.path != nil { try await owners.content.abandon(entry) }
  }

  /// W8 alone routes the global removal callback. Kind owners can call this exact transaction;
  /// normal placement, scanning, source events and tools cannot manufacture a removal intent.
  public func applyRemoval(_ entry: ArrivalEntry) async throws -> ArrivalPlacementReceipt {
    try await authority.check()
    try validate(entry)
    guard entry.removed != nil else { throw Failure.invalidEntry }
    try await authority.call { [browser, passwords, history] in
      switch entry.kind {
      case BackendArrivalBrowser.kind: try await browser.applyRemoval(entry)
      case BackendArrivalBrowserPasswords.kind: try await passwords.applyRemoval(entry)
      case BackendArrivalHistory.kind: try await history.applyRemoval(entry)
      default: throw Failure.invalidEntry
      }
    }
    return .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256,
      normalizedSha256: entry.normalizedSha256)
  }

  public func start() async throws {
    try await authority.check()
    if started { return }
    guard !starting else { throw Failure.busy }
    starting = true
    defer { starting = false }
    do {
      try await owners.start()
      try await authority.check()
      let changes = try await owners.changes()
      try await authority.check()
      observation = Task { [weak self, authority, owners] in
        do {
          for try await kind in changes {
            try await authority.check()
            guard Self.kinds.contains(kind) else { throw Failure.invalidEntry }
            await owners.changed(kind)
            try await authority.check()
          }
          try await authority.check()
          throw Failure.sourceObservation
        } catch is CancellationError {
          // Explicit cancellation is the observation's normal detach path.
        } catch { await self?.observationFailed() }
      }
      started = true
      for kind in Self.kinds.sorted() { try await authority.check(); await owners.changed(kind) }
    } catch { await stop(); throw error }
  }

  public func event(_ type: String) async throws { try await authority.call { try await owners.event(type) } }
  public func catalog(_ index: ArrivalVerifiedIndex, result: ArrivalReceiveResult?) async throws {
    try await authority.check()
    try await published.accept(index)
    try await authority.call { try await owners.catalog(index, result) }
  }
  public func action(_ action: ArrivalPageAction) async throws -> Bool {
    try await authority.check()
    guard case .retry(let kind?, _) = action, Self.kinds.contains(kind) else { return false }
    await owners.changed(kind)
    try await authority.check()
    return true
  }

  public func stop() async {
    guard !stopped else { return }
    stopped = true
    authority.detach()
    let task = observation
    observation = nil
    task?.cancel()
    let files = staged.values.filter { $0.entry.path != nil }.map(\.entry)
    staged.removeAll(); pinned.removeAll()
    await published.stop()
    // The actual owner drains its edit/file operations before clearing its staged exports.
    await owners.stop()
    for entry in files { await cleanup(entry) }
    await task?.value
  }

  private func cleanup(_ entry: ArrivalEntry) async {
    do { try await owners.content.abandon(entry) }
    catch { await owners.failure(.cleanup) }
  }
  private func observationFailed() async { await owners.failure(.sourceObservation) }
  private func validate(_ entry: ArrivalEntry) throws {
    switch entry.kind {
    case BackendArrivalBrowser.kind: _ = try BackendArrivalBrowser.record(entry)
    case BackendArrivalBrowserPasswords.kind: _ = try BackendArrivalBrowserPasswords.record(entry)
    case BackendArrivalHistory.kind: _ = try BackendArrivalHistory.record(entry)
    default: throw Failure.invalidEntry
    }
  }

  private actor Cursor {
    let entries: [ArrivalEntry]
    let authority: Authority
    var offset = 0
    init(entries: [ArrivalEntry], authority: Authority) { self.entries = entries; self.authority = authority }
    func next() async throws -> ArrivalEntry? {
      try await authority.check()
      guard offset < entries.count else { return nil }
      let entry = entries[offset]; offset += 1
      return entry
    }
  }
}

extension BackendArrivalW5Browser {
  public func definitions(access: BackendDeckToolsAppAccess) async throws -> [BackendDeckToolsDefinition] {
    try await authority.check()
    return try [false, true].map { mutation in
      let id = mutation ? "cloud.browser.arrival.retry" : "cloud.browser.arrival.status"
      let title = mutation ? "Retry browser arrival" : "Read browser arrival"
      let tier: BackendMCPTier = mutation ? .act : .read
      let string: NativeRPCValue = .object([.init("type", .string("string")), .init("minLength", .number(1))])
      let schema: NativeRPCValue = .object([
        .init("type", .string("object")), .init("additionalProperties", .bool(false)),
        .init("required", .array([.string("kind")])),
        .init("properties", .object([.init("kind", string), .init("project", string), .init("profile", string)]))])
      let spec = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"),
        description: title + ".", inputSchema: schema, tier: tier)
      return BackendDeckToolsDefinition(spec: spec, title: title) { [authority, owners] context, args in
        do {
          try await authority.check()
          guard !context.cancellation.isCancelled, context.allowedTiers.contains(tier),
            context.allowedTools.contains(id) || context.allowedTools.contains(spec.wireName) else {
            throw NativeRPCError(code: "not-granted", message: "This browser arrival action is not allowed.")
          }
          try BackendDeckCoreCatalogueSchema.check(tool: spec, arguments: args)
          let requested = ToolScope(kind: try args["kind"].requireString("kind", nonempty: true),
            projectId: args["project"].string, profileId: args["profile"].string)
          guard Self.kinds.contains(requested.kind), requested.profileId.map(BackendBrowserProfiles.validID) ?? true else {
            throw Failure.invalidEntry
          }
          if let project = requested.projectId { try CloudArrivalWire.stableId(project) }
          _ = try await access.caller(context)
          let scope = try await owners.tools.scope(context, requested)
          guard scope == requested else { throw Failure.invalidEntry }
          try await access.authorize(context, id, args, tier, title, false)
          try await authority.check()
          guard !context.cancellation.isCancelled,
            try await owners.tools.scope(context, requested) == scope else { throw CancellationError() }
          let value: NativeRPCValue
          if mutation {
            await owners.changed(scope.kind)
            value = .object([.init("requested", .bool(true))])
          } else {
            let counts = try await owners.tools.currentCounts(context, scope)
            value = .object([.init("items", .string(String(counts.items.value))), .init("bytes", .string(String(counts.bytes.value)))])
          }
          try await authority.check()
          guard !context.cancellation.isCancelled else { throw CancellationError() }
          try await access.record(context, id, args, value)
          return .value(value)
        } catch is CancellationError { throw CancellationError() }
        catch { throw NativeRPCError(code: "browser-arrival-unavailable", message: "Browser arrival is unavailable for this request.") }
      }
    }
  }
}
