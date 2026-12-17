import Foundation
import TerminalDeckNativeCore

/// Required packages use the released record adapter and its account store. Binary bytes never
/// travel as records: the retained installer resolves and verifies the official package locally.
public actor BackendCloudPrograms: CloudBrainRecordOwner {
  public typealias Manifest = BackendArrivalPrograms.Manifest
  public static let domain = "ai-programs"
  public static let inventoryRow = "I21"
  public static let table = CloudBrainMergeTable(domain: domain, version: 1, classes: ["manifest": .shared])
  public static let kind = CloudBrainRecordKind(prefix: "program:", table: table)

  public static func manifest(_ tool: String, version: String? = nil) -> Manifest? {
    switch tool {
    case "claude", "codex", "gh", "node": return .init(toolId: tool, source: .vendor, package: tool, version: version, executableNames: [tool])
    case "gemini": return .init(toolId: tool, source: .npm, package: "@google/gemini-cli", version: version, executableNames: [tool])
    default: return nil
    }
  }

  public static func version(fromProbe text: String?) -> String? {
    guard let text, let regex = try? NSRegularExpression(pattern: #"(?:^|\s)v?([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.-]+)?)(?=\s|$)"#),
      let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
      let range = Range(match.range(at: 1), in: text) else { return nil }
    return String(text[range])
  }

  /// This is the required-program owner, not an inventory guessed from V2 catalogue entries.
  /// The same lock protects record replacement and the installer's final physical activation.
  final class Required: @unchecked Sendable {
    let file: URL
    private let lock = NSLock()
    private var values: [String: Manifest]
    private var stopped = false
    let enabled: @Sendable () -> Bool
    init(file: URL, enabled: @escaping @Sendable () -> Bool) throws {
      self.file = file
      self.enabled = enabled
      if FileManager.default.fileExists(atPath: file.path) {
        values = try JSONDecoder().decode([String: Manifest].self, from: Data(contentsOf: file))
        for (key, value) in values {
          try BackendArrivalPrograms.validate(value)
          guard key == value.toolId else { throw CloudFailure.invalidRequest }
        }
      } else { values = [:] }
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
    }
    func read() throws -> [String: Manifest] {
      try lock.withLock {
        guard !stopped else { throw CancellationError() }
        return values
      }
    }
    func write(_ value: Manifest, expecting: Manifest?, onlyIfMissing: Bool = false) throws {
      try lock.withLock {
        guard !stopped, enabled() else { throw CancellationError() }
        if onlyIfMissing, values[value.toolId] != nil { return }
        guard values[value.toolId] == expecting else { throw CloudRecordRefusal(reason: "This program requirement changed on this Mac.") }
        var next = values
        next[value.toolId] = value
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(next).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        values = next
      }
    }
    func mutate(_ request: BackendArrivalPrograms.Request, _ work: () throws -> Void) throws {
      try lock.withLock {
        guard !stopped, enabled(), values[request.manifest.toolId] == request.manifest else {
          throw CancellationError()
        }
        try work()
      }
    }
    func stop() { lock.withLock { stopped = true } }
  }

  private let required: Required
  private let discover: @Sendable () async throws -> [Manifest]
  private let programs: BackendArrivalPrograms
  private let generation: String
  private let observation: BackendArrivalW4AI.Observation
  private var work: Task<Void, Never>?
  private var changes: Task<Void, Never>?
  private var requested = false
  private var stopped = false
  private var selection: [Manifest]?
  private var ready = Set<String>()
  /// Local discovery runs once per start, after an install finishes and on a manual change; the
  /// 10-second look sends the list it already holds.
  private var discovered = false
  /// A program that could not be installed waits longer each time (this run only); a changed record,
  /// a manual install or the next start tries again at once.
  private struct Backoff { let manifest: Manifest; let attempts: Int; let notBefore: ContinuousClock.Instant }
  private var backoff: [String: Backoff] = [:]

  private init(required: Required, programs: BackendArrivalPrograms, generation: String,
    observation: BackendArrivalW4AI.Observation, discover: @escaping @Sendable () async throws -> [Manifest]) {
    self.required = required
    self.programs = programs
    self.generation = generation
    self.observation = observation
    self.discover = discover
  }

  public struct Running: Sendable {
    public let owner: BackendCloudPrograms
    public let adapter: CloudBrainRecordAdapter
    public let activation: CloudBrainRecordActivation
    public func start(outbox: any CloudOutboxPort) async throws {
      try await activation.start(outbox: outbox)
      await owner.watch(activation: activation, outbox: outbox)
      await owner.catchUp()
    }
    public func stop() async {
      await owner.stop()
      await activation.stop()
    }
  }

  public static func make(cloudFolder: URL, subjectHash: String, deviceId: String,
    installer: BackendAIToolInstaller, toolsRoot: URL, lifetime: CloudArrivalWriteLifetime,
    serviceTime: @escaping @Sendable () -> Int64?, enabled: @escaping @Sendable () -> Bool,
    discover: @escaping @Sendable () async throws -> [Manifest],
    outside: (@Sendable (Manifest) async -> Bool)? = nil,
    io: BackendAIToolInstaller.ArrivalIO = .official, every: Duration? = .seconds(10)) async throws -> Running {
    try lifetime.check()
    guard enabled() else { throw CancellationError() }
    let directory = cloudFolder.appendingPathComponent(subjectHash + "/programs", isDirectory: true)
    let required = try Required(file: directory.appendingPathComponent("required-programs.json"), enabled: enabled)
    // Reuse only the installer's account/stop guard. No V2 engine, catalogue codec, admission,
    // task link or receipt chain participates in this released record path.
    let authority = BackendArrivalW4AI.Authority(subject: subjectHash, deviceId: deviceId, lifetime: lifetime, check: {
      guard enabled() else { throw CancellationError() }
    })
    let ownership = BackendAIToolInstaller.ArrivalOwnership(toolsRoot: toolsRoot, authority: authority,
      disposition: { manifest in
        guard enabled() else { return .syncOff }
        return try required.read()[manifest.toolId] == manifest ? .required : .notOnThisDevice
      }, authorize: { request, context in
        // Automatic catch-up is owned by this authenticated account. An RPC never acquires
        // lifecycle authority; existing manual install actions retain their own approval gate.
        guard context == nil, enabled() else { return false }
        try authority.checkSynchronous()
        return try required.read()[request.manifest.toolId] == request.manifest
      }, consent: { _ in .waiting }, withOwnerMutation: { request, write in try required.mutate(request, write) })
    let attachment = try await BackendCloudToolsInstallers.helperAttachment(installer: installer, ownership: ownership, io: io)
    #if arch(arm64)
    let platform = "macos-arm64"
    #else
    let platform = "macos-x86_64"
    #endif
    var ports = BackendCloudToolsInstallers.arrival(attachment.arrival)
    // A program this Mac already runs from outside the app folder is used as it is, as the
    // released app does (his own copy wins on the PATH); no second copy is installed.
    if let outside { ports = ports.confirming(outside) }
    let programs = try BackendArrivalPrograms(platform: platform, appToolsRoot: toolsRoot, ports: ports)
    let owner = BackendCloudPrograms(required: required, programs: programs, generation: subjectHash,
      observation: attachment.observation, discover: discover)
    let account = try CloudBrainAgentsAccount(subjectHash: subjectHash, deviceID: deviceId)
    let store = try CloudBrainAgentsStore(directory: directory, account: account, clock: .service(serviceTime))
    let origins = try CloudBrainRecordOrigins(cloudFolder: directory, account: subjectHash, fileName: "origins.json")
    let adapter = try CloudBrainRecordAdapter(domain: domain, inventoryRow: inventoryRow, sourceId: "required-programs",
      kinds: [kind], store: store, account: account, owner: owner, origins: origins)
    return .init(owner: owner, adapter: adapter,
      activation: try CloudBrainRecordActivation(adapters: [adapter], store: store, every: every))
  }

  private static func record(_ manifest: Manifest) throws -> NativeRPCValue {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return .object([.init("manifest", .string(String(decoding: try encoder.encode(manifest), as: UTF8.self)))])
  }
  private static func parse(entity: String, value: NativeRPCValue) throws -> Manifest {
    guard let id = kind.id(of: entity), let text = value["manifest"].string else { throw CloudFailure.invalidRequest }
    let manifest = try JSONDecoder().decode(Manifest.self, from: Data(text.utf8))
    try BackendArrivalPrograms.validate(manifest)
    guard manifest.toolId == id else { throw CloudFailure.invalidRequest }
    return manifest
  }
  public func cloudRecords() async throws -> [String: NativeRPCValue] {
    guard !stopped else { throw CancellationError() }
    if !discovered {
      for manifest in try await discover() {
        try BackendArrivalPrograms.validate(manifest)
        // Absence of a binary after a reset is never a removal. Existing required records win
        // over local discovery, which has no authority to replace an account's pinned package.
        try required.write(manifest, expecting: nil, onlyIfMissing: true)
      }
      discovered = true
    }
    let records = try Dictionary(uniqueKeysWithValues: required.read().values.map { (Self.kind.entity($0.toolId), try Self.record($0)) })
    catchUp()
    return records
  }
  public func cloudPlan(entity: String, cloud: NativeRPCValue?) async throws -> CloudBrainRecordPlan {
    let mine = try required.read()[Self.kind.id(of: entity) ?? ""].map(Self.record)
    guard let cloud else { return .init(store: mine) }
    _ = try Self.parse(entity: entity, value: cloud)
    return .init(store: cloud)
  }
  public func cloudWrite(entity: String, value: NativeRPCValue, expecting: NativeRPCValue?) async throws {
    let next = try Self.parse(entity: entity, value: value)
    let before = try expecting.map { try Self.parse(entity: entity, value: $0) }
    try required.write(next, expecting: before)
    ready.remove(next.toolId)
    backoff[next.toolId] = nil
    // Do not hold the sync engine's apply operation while downloading a package.
    catchUp()
  }
  public func cloudImported(_ entities: [String]) async {}

  private func watch(activation: CloudBrainRecordActivation, outbox: any CloudOutboxPort) {
    guard changes == nil, !stopped else { return }
    let events = observation.events
    changes = Task { [weak self] in
      for await event in events {
        guard !Task.isCancelled, let self else { return }
        if case .installerFinished = event { await self.rediscover() }
        if case .sourceChanged("ai-programs") = event {
          do {
            try await self.captureManualInstall()
            _ = try await activation.sync(outbox: outbox)
          } catch is CancellationError { return }
          catch { _ = CloudSyncDiagnostics.shared.report("AI program requirements", error) }
        }
      }
    }
  }
  private func captureManualInstall() async throws {
    guard !stopped else { throw CancellationError() }
    for manifest in try await discover() {
      try BackendArrivalPrograms.validate(manifest)
      let previous = try required.read()[manifest.toolId]
      if previous != manifest { try required.write(manifest, expecting: previous) }
    }
    discovered = true
    backoff = [:]
    catchUp()
  }
  private func rediscover() { discovered = false }

  /// Existing capture/setup events retry incomplete requirements; no independent polling loop.
  public func catchUp() {
    guard !stopped else { return }
    requested = true
    guard work == nil else { return }
    work = Task { await reconcile() }
  }
  private func reconcile() async {
    defer { work = nil }
    while requested, !stopped, !Task.isCancelled {
      requested = false
      do {
        let manifests = try required.read().values.sorted { $0.toolId < $1.toolId }
        if manifests != selection {
          try await programs.begin(generation: generation, manifests: manifests)
          selection = manifests
          ready = []
        }
        for manifest in manifests where !ready.contains(manifest.toolId) {
          try Task.checkCancellation()
          if manifest.requiresOSConsent {
            _ = try await programs.waitForPerson(toolId: manifest.toolId)
            continue
          }
          if let wait = backoff[manifest.toolId], wait.manifest == manifest, ContinuousClock.now < wait.notBefore { continue }
          let status = try await programs.install(toolId: manifest.toolId, expectedManifest: manifest)
          if status.state == .ready {
            ready.insert(manifest.toolId)
            backoff[manifest.toolId] = nil
          } else if status.reason != .installing {
            let previous = backoff[manifest.toolId].flatMap { $0.manifest == manifest ? $0.attempts : nil } ?? 0
            let seconds = min(30 << min(previous, 7), 3_600)
            backoff[manifest.toolId] = .init(manifest: manifest, attempts: previous + 1, notBefore: .now + .seconds(seconds))
          }
        }
      } catch is CancellationError { return }
      catch { _ = CloudSyncDiagnostics.shared.report("AI programs on this Mac", error) }
    }
  }
  public func status() async -> BackendArrivalPrograms.Snapshot { await programs.status() }
  /// Tests and shutdown join the owned work, never an arbitrary delay or a success stand-in.
  public func waitForCatchUp() async { await work?.value }
  public func stop() async {
    stopped = true
    required.stop()
    work?.cancel()
    changes?.cancel()
    await observation.cancel()
    await changes?.value
    changes = nil
    await work?.value
    work = nil
  }
}
