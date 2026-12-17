import Foundation
import TerminalDeckNativeCore

/// An adapter to the retained installer. No package manager, shell, approval UI or
/// installation store lives here. The request is made concrete BEFORE staging.
public enum BackendArrivalHelperInstall {
  public enum Failure: Error, Equatable, Sendable {
    case unavailable, destination, untrustedPackage, changed, approval, integrity, incomplete
  }

  struct Execution: Sendable {
    let request: BackendArrivalPrograms.Request
    let artifact: BackendArrivalPrograms.Artifact
    let rpc: NativeRPCContext?
    let authority: BackendArrivalW4AI.Authority
    let execute: @Sendable (BackendArrivalPrograms.Request, BackendArrivalPrograms.Artifact, NativeRPCContext?) async throws -> BackendArrivalPrograms.Observation
    let inspect: @Sendable (BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Observation?
  }
  @TaskLocal static var execution: Execution?

  /// G49. Only the attachment adapter can supply the retained installer and the
  /// exact authorization/stage binding. TaskLocal carries that binding; it grants
  /// no write authority. G48 still holds the real owner's final transaction.
  public static func install(_ request: BackendArrivalPrograms.Request,
    artifact: BackendArrivalPrograms.Artifact,
    rpc: NativeRPCContext?, lifetime: CloudArrivalWriteLifetime) async throws -> BackendArrivalPrograms.Observation {
    guard let bound = execution else { throw Failure.unavailable }
    guard bound.authority.lifetime === lifetime,
      bound.request == request, bound.artifact == artifact,
      sameRPC(bound.rpc, rpc) else { throw Failure.changed }
    try validate(request, artifact: artifact)
    try await bound.authority.check()
    let installed = try await bound.execute(request, artifact, rpc)
    try await bound.authority.check()
    // A successful process or cached status is insufficient. G48 verifies the
    // package/dependencies; the retained discovery owner reopens the result too.
    guard let physical = try await bound.inspect(request) else { throw Failure.incomplete }
    try await bound.authority.check()
    try validate(physical, request: request)
    guard installed == physical else { throw Failure.changed }
    try bound.authority.checkSynchronous()
    return physical
  }

  static func sameRPC(_ lhs: NativeRPCContext?, _ rhs: NativeRPCContext?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): return true
    case (.some(let a), .some(let b)):
      return a.caller == b.caller && a.ownerID == b.ownerID && a.requestID == b.requestID
        && a.origin == b.origin && a.capabilities == b.capabilities
    default: return false
    }
  }

  static func concrete(_ request: BackendArrivalPrograms.Request, root: URL) throws -> BackendArrivalPrograms.Request {
    try BackendArrivalPrograms.validate(request.manifest)
    guard !BackendAIToolInstallPlan.tools.contains(request.manifest.toolId),
      absolute(root) else { throw Failure.destination }
    let destination = root.appendingPathComponent(request.manifest.toolId, isDirectory: true)
    switch request.destination {
    case .helper: break
    case .appOwned(let existing):
      guard existing == destination else { throw Failure.destination }
    }
    let result = BackendArrivalPrograms.Request(operationId: request.operationId,
      manifest: request.manifest, package: request.package, platform: request.platform,
      destination: .appOwned(destination))
    try validate(result)
    return result
  }

  static func validate(_ request: BackendArrivalPrograms.Request,
    artifact: BackendArrivalPrograms.Artifact? = nil) throws {
    try BackendArrivalPrograms.validate(request.manifest)
    guard !BackendAIToolInstallPlan.tools.contains(request.manifest.toolId),
      request.platform == "macos-arm64" || request.platform == "macos-x86_64",
      request.package.source != .winget, request.package.source == request.manifest.source,
      request.package.package == (request.manifest.platformPackages[request.platform] ?? request.manifest.package),
      !request.package.version.isEmpty, !["*", "latest"].contains(request.package.version),
      !request.package.version.contains(where: { $0.isWhitespace || $0 == "\0" }),
      request.manifest.version == nil || request.manifest.version == request.package.version,
      hash(request.package.sha256), !request.package.artifactId.isEmpty,
      request.manifest.verification.sha256 == nil || request.manifest.verification.sha256 == request.package.sha256 else {
      throw Failure.untrustedPackage
    }
    guard case .appOwned(let destination) = request.destination, absolute(destination) else { throw Failure.destination }
    if let artifact {
      guard !artifact.reference.isEmpty, !artifact.reference.contains("\0"),
        artifact.sha256 == request.package.sha256 else { throw Failure.integrity }
    }
  }

  static func validate(_ observation: BackendArrivalPrograms.Observation,
    request: BackendArrivalPrograms.Request) throws {
    guard case .appOwned(let root) = request.destination,
      observation.packageVerified, observation.executableVerified,
      observation.packageSHA256 == request.package.sha256,
      observation.version == request.package.version,
      request.manifest.executableNames.contains(observation.executableName),
      observation.executable.lastPathComponent == observation.executableName,
      absolute(observation.executable),
      observation.executable.path.hasPrefix(root.path + "/"),
      observation.executable.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else {
      throw Failure.integrity
    }
    // This no-follow, descriptor-relative reader belongs to the same retained
    // installer. It rejects missing/empty files and links posing as executables.
    let package = root.appendingPathComponent(".arrival", isDirectory: true)
      .appendingPathComponent(request.package.sha256, isDirectory: true).appendingPathComponent("package")
    let bytes = try BackendAIToolInstaller.arrivalDigest(package)
    guard bytes.bytes > 0, bytes.sha256 == request.package.sha256,
      try BackendAIToolInstaller.arrivalDigest(observation.executable).bytes > 0 else { throw Failure.integrity }
  }

  private static func absolute(_ url: URL) -> Bool {
    url.isFileURL && url.path.hasPrefix("/") && url.path != "/"
      && url.standardizedFileURL.path == url.path && !url.path.contains("\0")
  }
  private static func hash(_ value: String) -> Bool {
    value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}

/// Transient call/stage bookkeeping only. Installation, durable original state,
/// exclusion, grants and OS consent remain in the retained owners supplied here.
actor BackendArrivalHelperRoute {
  typealias Execute = @Sendable (BackendArrivalPrograms.Request, BackendArrivalPrograms.Artifact, NativeRPCContext?) async throws -> BackendArrivalPrograms.Observation
  private struct Prepared: Sendable {
    let original: BackendArrivalPrograms.Request
    let concrete: BackendArrivalPrograms.Request
    let rpc: NativeRPCContext?
    var artifact: BackendArrivalPrograms.Artifact?
    var consented: Bool
    var staging = false
  }
  let authority: BackendArrivalW4AI.Authority
  private let root: URL
  private let adapter: BackendCloudToolsInstallers.Arrival
  private let execute: Execute
  private let drain: @Sendable () async -> Void
  private var prepared: [UUID: Prepared] = [:]
  private var calls: [UUID: @Sendable () -> Void] = [:]
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var stopped = false
  private var draining = false
  private var drained = false
  private var drainWaiters: [CheckedContinuation<Void, Never>] = []

  init(root: URL, authority: BackendArrivalW4AI.Authority, adapter: BackendCloudToolsInstallers.Arrival,
    execute: @escaping Execute, drain: @escaping @Sendable () async -> Void) {
    self.root = root
    self.authority = authority
    self.adapter = adapter
    self.execute = execute
    self.drain = drain
  }

  private func check() throws {
    guard !stopped else { throw CancellationError() }
    try authority.checkSynchronous()
  }
  private func request(_ original: BackendArrivalPrograms.Request) throws -> BackendArrivalPrograms.Request {
    try check()
    return try BackendArrivalHelperInstall.concrete(original, root: root)
  }
  /// Each outside call is cancelled by its caller AND by its own attachment stop.
  /// No lock crosses an await, and stop waits until the retained owner returns.
  private func call<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try check()
    let id = UUID(), authority = authority
    let task = Task { try await authority.call(work) }
    calls[id] = { task.cancel() }
    defer {
      calls[id] = nil
      if calls.isEmpty {
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting { waiter.resume() }
      }
    }
    let value = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    try check()
    return value
  }

  func inspect(_ original: BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Observation? {
    let concrete = try request(original), adapter = adapter
    guard let value = try await call({ try await adapter.observe(concrete) }) else { return nil }
    try BackendArrivalHelperInstall.validate(value, request: concrete)
    try check()
    return value
  }
  func authorize(_ original: BackendArrivalPrograms.Request, rpc: NativeRPCContext?) async throws -> Bool {
    let concrete = try request(original), adapter = adapter
    guard prepared[original.operationId] == nil else { throw BackendArrivalHelperInstall.Failure.changed }
    // Reserve this id before suspension. It is a call binding, not a durable write lease.
    prepared[original.operationId] = .init(original: original, concrete: concrete, rpc: rpc,
      consented: !original.manifest.requiresOSConsent)
    do {
      let allowed = try await call { try await adapter.authorize(concrete, rpc) }
      if !allowed { prepared[original.operationId] = nil }
      return allowed
    } catch {
      prepared[original.operationId] = nil
      throw error
    }
  }
  func consent(_ original: BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Consent {
    let concrete = try request(original), adapter = adapter
    guard prepared[original.operationId]?.original == original else { throw BackendArrivalHelperInstall.Failure.approval }
    do {
      let value = try await call { try await adapter.osConsent(concrete) }
      if value != .satisfied { prepared[original.operationId] = nil }
      else { prepared[original.operationId]?.consented = true }
      return value
    } catch {
      prepared[original.operationId] = nil
      throw error
    }
  }
  func stage(_ original: BackendArrivalPrograms.Request) async throws -> BackendArrivalPrograms.Artifact {
    _ = try request(original)
    guard let permit = prepared[original.operationId], permit.original == original, permit.artifact == nil, permit.consented, !permit.staging else {
      throw BackendArrivalHelperInstall.Failure.approval
    }
    prepared[original.operationId]?.staging = true
    let adapter = adapter
    do {
      let artifact = try await call { try await adapter.stageVerified(permit.concrete) }
      try BackendArrivalHelperInstall.validate(permit.concrete, artifact: artifact)
      guard prepared[original.operationId]?.original == original else { throw BackendArrivalHelperInstall.Failure.changed }
      prepared[original.operationId]?.artifact = artifact
      prepared[original.operationId]?.staging = false
      return artifact
    } catch {
      prepared[original.operationId] = nil
      throw error
    }
  }
  func install(_ original: BackendArrivalPrograms.Request, artifact: BackendArrivalPrograms.Artifact) async throws -> BackendArrivalPrograms.InstallResult {
    _ = try request(original)
    guard let permit = prepared.removeValue(forKey: original.operationId),
      permit.original == original, permit.artifact == artifact, permit.consented else { throw BackendArrivalHelperInstall.Failure.changed }
    let adapter = adapter
    guard try await call({ try await adapter.disposition(permit.concrete.manifest) }) == .required else {
      throw BackendArrivalHelperInstall.Failure.changed
    }
    let bound = BackendArrivalHelperInstall.Execution(request: permit.concrete, artifact: artifact,
      rpc: permit.rpc, authority: authority, execute: execute, inspect: adapter.observe)
    _ = try await call {
      try await BackendArrivalHelperInstall.$execution.withValue(bound) {
        try await BackendArrivalHelperInstall.install(permit.concrete, artifact: artifact,
          rpc: permit.rpc, lifetime: bound.authority.lifetime)
      }
    }
    return .completed
  }

  func stop() async {
    if !stopped {
      stopped = true
      // The supplied authority is this very attachment's existing fence.
      authority.stop()
      prepared.removeAll()
      for cancel in calls.values { cancel() }
    }
    if !calls.isEmpty { await withCheckedContinuation { waiters.append($0) } }
    // Concurrent old stops share one drain. A newer attachment has a different
    // route and ownership id and cannot be reached through this callback.
    guard !drained else { return }
    if draining {
      await withCheckedContinuation { drainWaiters.append($0) }
      return
    }
    draining = true
    await drain()
    drained = true
    let waiting = drainWaiters
    drainWaiters.removeAll()
    for waiter in waiting { waiter.resume() }
  }
}
