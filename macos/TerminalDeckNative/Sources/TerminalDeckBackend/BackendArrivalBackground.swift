import Foundation
import TerminalDeckNativeCore

public struct BackendArrivalBackgroundDefinition: Codable, Equatable, Sendable {
  public enum Environment: Codable, Equatable, Sendable {
    case literal(String)
    case path(PortablePath)
    case secretRef(String)
    private enum CodingKeys: String, CodingKey { case literal, path, secretRef }
    public init(from decoder: any Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      guard c.allKeys.count == 1 else { throw BackendArrivalBackgroundFailure.invalidDefinition }
      if c.contains(.literal) { self = .literal(try c.decode(String.self, forKey: .literal)) }
      else if c.contains(.path) { self = .path(try c.decode(PortablePath.self, forKey: .path)) }
      else { self = .secretRef(try c.decode(String.self, forKey: .secretRef)) }
    }
    public func encode(to encoder: any Encoder) throws {
      var c = encoder.container(keyedBy: CodingKeys.self)
      switch self {
      case .literal(let value): try c.encode(value, forKey: .literal)
      case .path(let path): try c.encode(path, forKey: .path)
      case .secretRef(let id): try c.encode(id, forKey: .secretRef)
      }
    }
  }
  public let itemId: String
  public let name: String
  public let platform: String
  public let program: ToolRef
  public let args: [PortableArg]
  public let cwd: PortablePath
  public let env: [String: Environment]
  /// Kept as inert metadata. Scheduling and existing local lifecycle belong to their original owner (U03).
  public let schedule: CloudValue?
  public let ports: [Int]
  public let autostart: Bool
  public init(itemId: String, name: String, platform: String, program: ToolRef, args: [PortableArg],
              cwd: PortablePath, env: [String: Environment] = [:], schedule: CloudValue? = nil,
              ports: [Int] = []) throws {
    self.itemId = itemId
    self.name = name
    self.platform = platform
    self.program = program
    self.args = args
    self.cwd = cwd
    self.env = env
    self.schedule = schedule
    self.ports = ports
    autostart = false
    try validate()
  }
  public func validate() throws {
    guard !itemId.isEmpty, !name.isEmpty, !platform.isEmpty, !autostart,
          !itemId.contains("\0"), !name.contains("\0"),
          !program.toolId.isEmpty, !program.toolId.contains("\0"),
          program.platformExecutable.map(PortablePath.validSegment) != false,
          Set(ports).count == ports.count, ports.allSatisfy({ (1...65535).contains($0) }) else {
      throw BackendArrivalBackgroundFailure.invalidDefinition
    }
    try cwd.validate()
    for arg in args {
      switch arg {
      case .literal(let value): guard !value.contains("\0") else { throw BackendArrivalBackgroundFailure.invalidDefinition }
      case .path(let path): try path.validate()
      }
    }
    for (key, value) in env {
      guard !key.isEmpty, !key.contains("="), !key.contains("\0") else { throw BackendArrivalBackgroundFailure.invalidDefinition }
      switch value {
      case .literal(let text): guard !text.contains("\0") else { throw BackendArrivalBackgroundFailure.invalidDefinition }
      case .path(let path): try path.validate()
      case .secretRef(let id): guard !id.isEmpty, !id.contains("\0") else { throw BackendArrivalBackgroundFailure.invalidDefinition }
      }
    }
  }
}

/// Outside account ownership stays outside this lane. The binding must perform an atomic account-scoped claim.
/// Claims are fenced and durable; no guessed endpoint, clock-based takeover, or process-local cross-device lock.
public protocol BackendArrivalBackgroundLeasePort: Sendable {
  func claim(itemId: String, deviceId: String, requestId: String, definitionHash: String) async throws -> BackendArrivalBackgroundClaim
  func isCurrent(_ lease: BackendArrivalBackgroundLease) async throws -> Bool
  func release(_ lease: BackendArrivalBackgroundLease) async throws
}

public struct BackendArrivalBackgroundLease: Equatable, Sendable {
  public let leaseId: String
  public let itemId: String
  public let deviceId: String
  public let requestId: String
  public let definitionHash: String
  public init(leaseId: String, itemId: String, deviceId: String, requestId: String, definitionHash: String) {
    self.leaseId = leaseId
    self.itemId = itemId
    self.deviceId = deviceId
    self.requestId = requestId
    self.definitionHash = definitionHash
  }
}

public enum BackendArrivalBackgroundClaim: Equatable, Sendable {
  case acquired(BackendArrivalBackgroundLease)
  case busy
}

/// Mutation generation is separate from the immutable receipt's physical ownership fence.
public protocol BackendArrivalBackgroundClaimsV2: BackendArrivalBackgroundLeasePort {
  func claim(itemId: String, deviceId: String, requestId: String,
    definitionHash: String, generation: String) async throws -> BackendArrivalBackgroundClaimV2
  func renew(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
    generation: String) async throws -> BackendArrivalBackgroundObservationV2
  func isCurrent(_ lease: BackendArrivalBackgroundLeaseV2,
    requestId: String) async throws -> BackendArrivalBackgroundObservationV2
  func release(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
    generation: String) async throws -> BackendArrivalBackgroundReleaseV2
}
extension BackendArrivalBackgroundClaimsV2 {
  // Keeping the old slot compatible does not permit erasing the service fence.
  public func claim(itemId: String, deviceId: String, requestId: String,
    definitionHash: String) async throws -> BackendArrivalBackgroundClaim { throw ArrivalFailure.unavailable }
  public func isCurrent(_ lease: BackendArrivalBackgroundLease) async throws -> Bool { throw ArrivalFailure.unavailable }
  public func release(_ lease: BackendArrivalBackgroundLease) async throws { throw ArrivalFailure.unavailable }
}
public struct BackendArrivalBackgroundLeaseV2: Codable, Equatable, Sendable {
  public let leaseId: String
  public let itemId: String
  public let deviceId: String
  public let requestId: String
  public let definitionHash: String
  public let fence: String
  public init(leaseId: String, itemId: String, deviceId: String,
    requestId: String, definitionHash: String, fence: String) {
    self.leaseId = leaseId
    self.itemId = itemId
    self.deviceId = deviceId
    self.requestId = requestId
    self.definitionHash = definitionHash
    self.fence = fence
  }
}
public struct BackendArrivalBackgroundRunningV2: Codable, Equatable, Sendable {
  public let deviceId: String
  public let deviceName: String
  public let since: Int64
  public let expiresAt: Int64
  public init(deviceId: String, deviceName: String, since: Int64, expiresAt: Int64) {
    self.deviceId = deviceId
    self.deviceName = deviceName
    self.since = since
    self.expiresAt = expiresAt
  }
}
public struct BackendArrivalBackgroundObservationV2: Sendable {
  public let current: Bool
  public let expiresAt: Int64?
  public let renewAfterMs: Int64?
  public let generation: String
  public let running: BackendArrivalBackgroundRunningV2?
  public init(current: Bool, expiresAt: Int64?, renewAfterMs: Int64?,
    generation: String, running: BackendArrivalBackgroundRunningV2?) {
    self.current = current
    self.expiresAt = expiresAt
    self.renewAfterMs = renewAfterMs
    self.generation = generation
    self.running = running
  }
}
public enum BackendArrivalBackgroundClaimV2: Sendable {
  case acquired(lease: BackendArrivalBackgroundLeaseV2, since: Int64,
    expiresAt: Int64, renewAfterMs: Int64, generation: String)
  case busy(running: BackendArrivalBackgroundRunningV2, generation: String)
}
public struct BackendArrivalBackgroundReleaseV2: Sendable {
  public let released: Bool
  public let generation: String
  public init(released: Bool, generation: String) { self.released = released
    self.generation = generation }
}
public protocol BackendArrivalBackgroundLaunchPermit: Sendable {
  func withLaunch<T>(_ operation: () throws -> T) throws -> T
}
public protocol BackendArrivalBackgroundExecutionV2: BackendArrivalBackgroundExecutionPort {
  func startV2(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLeaseV2,
    permit: any BackendArrivalBackgroundLaunchPermit) async throws -> BackendArrivalBackgroundStart
  /// Must also settle an unacknowledged spawn. Parent exit alone is not confirmation.
  func fenceAndConfirmExitV2(lease: BackendArrivalBackgroundLeaseV2) async throws
}
extension BackendArrivalBackgroundExecutionV2 {
  public func start(_ invocation: BackendArrivalBackgroundInvocation,
    lease: BackendArrivalBackgroundLease) async throws -> BackendArrivalBackgroundStart { throw ArrivalFailure.unavailable }
}
public struct BackendArrivalBackgroundManagedV2: Sendable {
  public let outcome: BackendArrivalBackground.Outcome
  public let fenceAndConfirmExit: (@Sendable () async throws -> Void)?
  public init(outcome: BackendArrivalBackground.Outcome,
    fenceAndConfirmExit: (@Sendable () async throws -> Void)?) {
    self.outcome = outcome
    self.fenceAndConfirmExit = fenceAndConfirmExit
  }
}
public struct BackendArrivalBackgroundInvocation: Equatable, Sendable {
  public let executable: String
  public let arguments: [String]
  public let cwd: String
  /// Resolved only immediately before the approved execution; never returned in a tool answer or progress record.
  public let environment: [String: String]
  public let ports: [Int]
  public init(executable: String, arguments: [String], cwd: String, environment: [String: String], ports: [Int]) {
    self.executable = executable
    self.arguments = arguments
    self.cwd = cwd
    self.environment = environment
    self.ports = ports
  }
}

public enum BackendArrivalBackgroundStart: Equatable, Sendable {
  case started(runId: String)
  /// The execution owner guarantees that no process exists before returning this outcome.
  case notStarted
}

public protocol BackendArrivalBackgroundExecutionPort: Sendable {
  func executableAvailable(_ executable: String, cwd: String) async throws -> Bool
  func portsAvailable(_ ports: [Int]) async throws -> Bool
  /// Recheck fencing and local port ownership at launch, deduplicate by lease/request identity, and retain the
  /// lease for the process lifetime. Release on confirmed exit. A thrown error is an uncertain start, not failure.
  /// Execute the executable and argument array directly, never through a joined shell command.
  func start(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLease) async throws -> BackendArrivalBackgroundStart
}

public enum BackendArrivalBackgroundFailure: Error, Equatable, Sendable {
  case invalidDefinition, unknownItem
}

public actor BackendArrivalBackground {
  public enum Reason: String, Codable, Sendable {
    case approvalRequired, alreadyRunning, platformUnavailable, missingTool, portInUse, checkUnavailable, ownershipUnavailable
    case leaseLost, missingSecret, unsafePath, startUnconfirmed, startFailed, releaseUnconfirmed, cancelled, disabled
  }
  public enum Outcome: Equatable, Sendable {
    case running(runId: String)
    case waiting(Reason)
  }
  public struct Event: Equatable, Sendable {
    public let itemId: String
    public let outcome: Outcome
    public let runningElsewhere: BackendArrivalBackgroundRunningV2?
    public init(itemId: String, outcome: Outcome, runningElsewhere: BackendArrivalBackgroundRunningV2? = nil) {
      self.itemId = itemId
      self.outcome = outcome
      self.runningElsewhere = runningElsewhere
    }
  }
  public struct Ports: Sendable {
    /// Bind the existing launch/tunnel owners; capture must not start, stop, rewrite or install any launch item.
    public let managed: (@Sendable (BackendArrivalBackgroundDefinition, String) async throws -> Outcome?)?
    public let definitions: @Sendable () async throws -> [BackendArrivalBackgroundDefinition]
    public let paths: @Sendable () async throws -> BackendArrivalPaths
    /// Existing person-approval rules, bound to this exact immutable definition. No caller-supplied approved flag.
    public let authorize: @Sendable (BackendArrivalBackgroundDefinition) async throws -> Bool
    public let secret: @Sendable (String) async throws -> String?
    public let lease: any BackendArrivalBackgroundLeasePort
    public let execution: any BackendArrivalBackgroundExecutionPort
    /// Event driven. This lane never manufactures arrival counts, verified roots or completion from process state.
    public let changed: @Sendable (Event) async -> Void
    public init(definitions: @escaping @Sendable () async throws -> [BackendArrivalBackgroundDefinition],
                paths: @escaping @Sendable () async throws -> BackendArrivalPaths,
                authorize: @escaping @Sendable (BackendArrivalBackgroundDefinition) async throws -> Bool,
                secret: @escaping @Sendable (String) async throws -> String?,
                lease: any BackendArrivalBackgroundLeasePort,
                execution: any BackendArrivalBackgroundExecutionPort,
                changed: @escaping @Sendable (Event) async -> Void,
                managed: (@Sendable (BackendArrivalBackgroundDefinition, String) async throws -> Outcome?)? = nil) {
      self.managed = managed
      self.definitions = definitions
      self.paths = paths
      self.authorize = authorize
      self.secret = secret
      self.lease = lease
      self.execution = execution
      self.changed = changed
    }
  }
  private let deviceId: String
  private let ports: Ports
  private let v2: PortsV2?
  private let timing: BackendArrivalBackgroundTimingV2
  private var runningV2: [String: RunV2] = [:]
  private var generationsV2: [String: String] = [:]
  private var ownersElsewhereV2: [String: BackendArrivalBackgroundRunningV2] = [:]
  private var stoppedV2 = false
  private var suspendedV2 = false
  private var busyRetriesV2: [String: Task<Void, Never>] = [:]
  private var renewingV2: Set<String> = []
  private var inFlight: Set<String> = []
  public init(deviceId: String, ports: Ports) throws {
    guard !deviceId.isEmpty else { throw BackendArrivalBackgroundFailure.invalidDefinition }
    self.deviceId = deviceId
    self.ports = ports
    v2 = nil
    timing = .live
  }
  public init(deviceId: String, ports: PortsV2, timing: BackendArrivalBackgroundTimingV2 = .live) throws {
    try CloudArrivalWire.uuid(deviceId)
    self.deviceId = deviceId
    self.v2 = ports
    self.timing = timing
    self.ports = Ports(definitions: ports.definitions, paths: ports.paths, authorize: ports.authorize,
      secret: ports.secret, lease: ports.lease, execution: ports.execution, changed: ports.changed)
  }
  public func capture() async throws -> [BackendArrivalBackgroundDefinition] {
    let definitions = try await ports.definitions()
    guard Set(definitions.map(\.itemId)).count == definitions.count else {
      throw BackendArrivalBackgroundFailure.invalidDefinition
    }
    for definition in definitions { try definition.validate() }
    return definitions.sorted { $0.itemId < $1.itemId }
  }

  /// Portable capture for owners whose original command is already parsed into declared path/literal arguments.
  /// A launchd shell script stays opaque; this lane never guesses its executable path fields by text replacement.
  public nonisolated static func capture(itemId: String, name: String, platform: String, program: ToolRef,
    args: [PortableArg], localCwd: String, env: [String: BackendArrivalBackgroundDefinition.Environment] = [:],
    schedule: CloudValue? = nil, ports: [Int] = [], paths: BackendArrivalPaths) throws -> BackendArrivalBackgroundDefinition {
    try .init(itemId: itemId, name: name, platform: platform, program: program, args: args,
              cwd: paths.export(localCwd), env: env, schedule: schedule, ports: ports)
  }

  /// Called by authenticated arrival lifecycle after a definition is restored. Account fencing
  /// chooses one runner; another computer's claim is shown as running elsewhere, without a question.
  public func restored(itemId: String, requestId: String) async throws -> Outcome {
    try await start(itemId: itemId, requestId: requestId, explicit: false)
  }

  /// Existing deliberate management still uses its ordinary approval tier.
  public func runHere(itemId: String, requestId: String) async throws -> Outcome {
    try await start(itemId: itemId, requestId: requestId, explicit: true)
  }

  private func start(itemId: String, requestId: String, explicit: Bool) async throws -> Outcome {
    guard UUID(uuidString: requestId) != nil else { throw BackendArrivalBackgroundFailure.invalidDefinition }
    if let v2 { return try await startV2(itemId: itemId, original: requestId, explicit: explicit, ports: v2) }
    guard inFlight.insert(itemId).inserted else { return .waiting(.alreadyRunning) }
    defer { inFlight.remove(itemId) }
    let definitions = try await capture()
    guard let definition = definitions.first(where: { $0.itemId == itemId }) else {
      throw BackendArrivalBackgroundFailure.unknownItem
    }
    guard definition.platform == "macos" else { return await report(itemId, .waiting(.platformUnavailable)) }
    if explicit {
      guard try await ports.authorize(definition) else { return await report(itemId, .waiting(.approvalRequired)) }
    }
    try Task.checkCancellation()
    if let managed = ports.managed, let result = try await managed(definition, requestId) {
      return await report(itemId, result)
    }
    let invocation: BackendArrivalBackgroundInvocation
    do {
      let paths = try await ports.paths()
      let command = try paths.invocation(definition.program, arguments: definition.args)
      let cwd = try paths.project(definition.cwd)
      guard command.executable.hasPrefix("/"), !command.executable.contains("\0") else {
        return await report(itemId, .waiting(.missingTool))
      }
      var environment: [String: String] = [:]
      for key in definition.env.keys.sorted() {
        guard let value = definition.env[key] else { throw BackendArrivalBackgroundFailure.invalidDefinition }
        switch value {
        case .literal(let text): environment[key] = text
        case .path(let path): environment[key] = try paths.project(path)
        case .secretRef(let id):
          guard let secret = try await ports.secret(id), !secret.contains("\0") else {
            return await report(itemId, .waiting(.missingSecret))
          }
          environment[key] = secret
        }
      }
      invocation = .init(executable: command.executable, arguments: command.arguments, cwd: cwd,
                          environment: environment, ports: definition.ports)
    } catch is CancellationError { throw CancellationError() }
    catch ArrivalPathFailure.missingTool { return await report(itemId, .waiting(.missingTool)) }
    catch { return await report(itemId, .waiting(.unsafePath)) }
    do {
      guard try await ports.execution.executableAvailable(invocation.executable, cwd: invocation.cwd) else {
        return await report(itemId, .waiting(.missingTool))
      }
      guard try await ports.execution.portsAvailable(invocation.ports) else {
        return await report(itemId, .waiting(.portInUse))
      }
    } catch is CancellationError { throw CancellationError() }
    catch { return await report(itemId, .waiting(.checkUnavailable)) }
    let hash = BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(definition))
    let lease: BackendArrivalBackgroundLease
    do {
      try Task.checkCancellation()
      switch try await ports.lease.claim(itemId: itemId, deviceId: deviceId, requestId: requestId, definitionHash: hash) {
      case .busy: return await report(itemId, .waiting(.alreadyRunning))
      case .acquired(let acquired): lease = acquired
      }
    } catch is CancellationError { return await report(itemId, .waiting(.cancelled)) }
    catch { return await report(itemId, .waiting(.ownershipUnavailable)) }
    // A malformed/foreign receipt must never authorize a start or the release of someone else's claim.
    guard lease.itemId == itemId, lease.deviceId == deviceId, lease.requestId == requestId,
          lease.definitionHash == hash, !lease.leaseId.isEmpty else {
      return await report(itemId, .waiting(.leaseLost))
    }
    do {
      try Task.checkCancellation()
      guard try await ports.lease.isCurrent(lease) else {
        return await report(itemId, .waiting(.leaseLost))
      }
    } catch {
      return await release(lease, outcome: .waiting(.leaseLost))
    }
    if Task.isCancelled { return await release(lease, outcome: .waiting(.cancelled)) }
    do {
      switch try await ports.execution.start(invocation, lease: lease) {
      case .started(let id):
        guard !id.isEmpty else { return await report(itemId, .waiting(.startUnconfirmed)) }
        return await report(itemId, .running(runId: id))
      case .notStarted: return await release(lease, outcome: .waiting(.startFailed))
      }
    } catch {
      // An acknowledgement can be lost after spawn. Keep fencing; never enable a duplicate by releasing here.
      return await report(itemId, .waiting(.startUnconfirmed))
    }
  }

  private func release(_ lease: BackendArrivalBackgroundLease, outcome: Outcome) async -> Outcome {
    do { try await ports.lease.release(lease) }
    catch { return await report(lease.itemId, .waiting(.releaseUnconfirmed)) }
    return await report(lease.itemId, outcome)
  }
  private func report(_ itemId: String, _ outcome: Outcome) async -> Outcome {
    await ports.changed(Event(itemId: itemId, outcome: outcome, runningElsewhere: ownersElsewhereV2[itemId]))
    return outcome
  }
}

extension BackendArrivalBackground {
  private enum LaunchV2: Sendable {
    case managed(BackendArrivalBackgroundManagedV2)
    case physical(BackendArrivalBackgroundStart)
  }
  private struct RunV2: Sendable {
    let lease: BackendArrivalBackgroundLeaseV2
    let permit: BackendArrivalBackgroundPermitV2
    var outcome: Outcome = .waiting(.startUnconfirmed)
    var physical = false
    var managedUncertain = false
    var launch: Task<LaunchV2, Error>?
    var renewal: Task<Void, Never>?
    var deadline: Task<Void, Never>?
    var exitObservation: Task<Void, Never>?
    var authorityObservation: Task<Void, Never>?
    var closing: Task<Outcome, Never>?
    var exitConfirmed = false
  }
  /// Named owner metadata is retained independently of a boolean waiting outcome.
  public func runningElsewhereV2(itemId: String) -> BackendArrivalBackgroundRunningV2? {
    ownersElsewhereV2[itemId]
  }
  private func startV2(itemId: String, original: String, explicit: Bool, ports: PortsV2) async throws -> Outcome {
    guard !stoppedV2, !suspendedV2 else { return .waiting(.disabled) }
    busyRetriesV2.removeValue(forKey: itemId)?.cancel()
    guard inFlight.insert(itemId).inserted else { return .waiting(.alreadyRunning) }
    defer { inFlight.remove(itemId) }
    let definitions = try await capture()
    guard let definition = definitions.first(where: { $0.itemId == itemId }) else {
      throw BackendArrivalBackgroundFailure.unknownItem
    }
    guard !stoppedV2, !suspendedV2 else { return .waiting(.disabled) }
    guard definition.platform == "macos" else { return await report(itemId, .waiting(.platformUnavailable)) }
    if explicit, !(try await ports.authorize(definition)) { return await report(itemId, .waiting(.approvalRequired)) }
    let hash = BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(definition))
    if let existing = runningV2[itemId] {
      if existing.lease.definitionHash == hash, existing.closing == nil,
        (try? existing.permit.withLaunch({})) != nil { return existing.outcome }
      _ = await endV2(existing.lease, outcome: .waiting(.leaseLost))
      guard runningV2[itemId] == nil else { return .waiting(.startUnconfirmed) }
    }
    try Task.checkCancellation()
    // The retained original/version is only logical attribution. Every service operation gets a fresh UUID.
    let claim: BackendArrivalBackgroundClaimV2
    let sent: Int64
    let authority: BackendArrivalBackgroundAccountAuthorityV2?
    do { (claim, sent, authority) = try await acquireV2(definition, hash: hash, ports: ports) }
    catch is CancellationError { return await report(itemId, .waiting(.cancelled)) }
    catch { return await report(itemId, .waiting(.ownershipUnavailable)) }
    let lease: BackendArrivalBackgroundLeaseV2
    let permit: BackendArrivalBackgroundPermitV2
    switch claim {
    case .busy(let running, let generation):
      try rememberV2(generation, item: itemId)
      ownersElsewhereV2[itemId] = running
      if !stoppedV2, !suspendedV2 { scheduleBusyV2(itemId: itemId, original: original, expiresAt: running.expiresAt) }
      return await report(itemId, .waiting(.alreadyRunning))
    case .acquired(let receipt, let since, let expiry, let renew, let generation):
      try BackendArrivalBackgroundWireV2.validate(receipt)
      guard receipt.itemId == itemId, receipt.deviceId == deviceId, receipt.definitionHash == hash,
        expiry > since, expiry - since == BackendArrivalBackgroundTimingV2.lapseMs,
        renew == BackendArrivalBackgroundTimingV2.renewMs else { return await report(itemId, .waiting(.leaseLost)) }
      try rememberV2(generation, item: itemId)
      lease = receipt
      do {
        guard let authority else { throw ArrivalFailure.unavailable }
        permit = try .init(lease: receipt, expiresAt: expiry, sentAt: sent, timing: timing, authority: authority)
      }
      catch {
        // Nothing was passed to any execution owner, so absence is known.
        do { try await releaseV2(receipt, ports: ports) }
        catch { return await report(itemId, .waiting(.releaseUnconfirmed)) }
        return await report(itemId, .waiting(.leaseLost))
      }
    }
    ownersElsewhereV2[itemId] = nil
    runningV2[itemId] = RunV2(lease: lease, permit: permit)
    armV2(lease, ports: ports)
    if stoppedV2 || Task.isCancelled { return await endV2(lease, outcome: .waiting(.cancelled)) }
    do {
      let observation = try await ports.lease.isCurrent(lease, requestId: Self.operationV2())
      try acceptObservationV2(observation, lease: lease)
      guard observation.current else { return await endV2(lease, outcome: .waiting(.leaseLost)) }
      try permit.withLaunch {}
      guard !stoppedV2, runningV2[itemId]?.lease == lease else { throw CancellationError() }
      let task = Task<LaunchV2, Error> { [weak self] in
        // A managed routine receives this same claim and permit; it must never claim a second time.
        guard let self else { throw CancellationError() }
        if let managed = ports.managed {
          try await self.beginManagedV2(lease)
          if let result = try await managed(definition, original, lease, permit) { return .managed(result) }
          try await self.managedAbsentV2(lease)
        }
        try await self.selectPhysicalV2(lease)
        let invocation = try await self.invocationV2(definition, ports: ports)
        try Task.checkCancellation()
        return .physical(try await ports.execution.startV2(invocation, lease: lease, permit: permit))
      }
      runningV2[itemId]?.launch = task
      let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
      guard runningV2[itemId]?.lease == lease, runningV2[itemId]?.closing == nil,
        !stoppedV2, !Task.isCancelled else { return await endV2(lease, outcome: .waiting(.cancelled)) }
      let outcome: Outcome
      switch result {
      case .managed(let managed):
        if case .running(let id) = managed.outcome {
          try permit.withLaunch {}
          guard !id.isEmpty, managed.fenceAndConfirmExit != nil else {
            return await endV2(lease, outcome: .waiting(.startUnconfirmed), retainRenewal: true)
          }
        }
        outcome = managed.outcome
      case .physical(.started(let id)):
        try permit.withLaunch {}
        guard !id.isEmpty else { return await endV2(lease, outcome: .waiting(.startUnconfirmed), retainRenewal: true) }
        outcome = .running(runId: id)
      case .physical(.notStarted): outcome = .waiting(.startFailed)
      }
      if case .waiting = outcome { return await endV2(lease, outcome: outcome) }
      runningV2[itemId]?.outcome = outcome
      return await report(itemId, outcome)
    } catch {
      // A lost reply can follow a real spawn. Invalidate launches, confirm physical absence, then release.
      return await endV2(lease, outcome: .waiting(Task.isCancelled ? .cancelled : .startUnconfirmed), retainRenewal: true)
    }
  }
  private func acquireV2(_ definition: BackendArrivalBackgroundDefinition, hash: String,
    ports: PortsV2) async throws -> (BackendArrivalBackgroundClaimV2, Int64, BackendArrivalBackgroundAccountAuthorityV2?) {
    // Bounded contention is retried by the existing authenticated event replay, not an acquisition poller.
    for _ in 0..<8 {
      try Task.checkCancellation()
      guard !stoppedV2 else { throw CancellationError() }
      let id = Self.operationV2(), sent = timing.now()
      do {
        let binding = BackendArrivalBackgroundClaimContextV2.Binding()
        let result = try await BackendArrivalBackgroundClaimContextV2.$current.withValue(binding) {
          try await ports.lease.claim(itemId: definition.itemId, deviceId: deviceId,
            requestId: id, definitionHash: hash, generation: generationsV2[definition.itemId] ?? "0")
        }
        if case .acquired(let receipt, _, _, _, _) = result, receipt.requestId != id { throw ArrivalFailure.identityMismatch }
        return (result, sent, binding.authority)
      } catch {
        guard let generation = Self.conflictV2(error, request: id) else { throw error }
        try rememberV2(generation, item: definition.itemId)
      }
    }
    throw ArrivalFailure.unavailable
  }
  private func beginManagedV2(_ lease: BackendArrivalBackgroundLeaseV2) throws {
    guard !stoppedV2, !suspendedV2, runningV2[lease.itemId]?.lease == lease,
      runningV2[lease.itemId]?.closing == nil else { throw CancellationError() }
    try runningV2[lease.itemId]?.permit.requireManagedFence()
    runningV2[lease.itemId]?.managedUncertain = true
  }
  private func managedAbsentV2(_ lease: BackendArrivalBackgroundLeaseV2) throws {
    if runningV2[lease.itemId]?.lease == lease {
      try runningV2[lease.itemId]?.permit.managedAbsent()
      runningV2[lease.itemId]?.managedUncertain = false
    }
  }
  private func scheduleBusyV2(itemId: String, original: String, expiresAt: Int64) {
    let timing = timing
    // Expiry produces no service event. This single acknowledgement-driven wake attempts NEW work;
    // only the service can grant it, even when this machine's wall clock is wrong.
    let difference = expiresAt.subtractingReportingOverflow(timing.wall())
    let delay = min(BackendArrivalBackgroundTimingV2.lapseMs,
      max(BackendArrivalBackgroundTimingV2.renewMs, difference.overflow ? BackendArrivalBackgroundTimingV2.renewMs : difference.partialValue))
    busyRetriesV2[itemId] = Task { [weak self] in
      do { try await timing.sleep(delay) } catch { return }
      guard !Task.isCancelled, let self else { return }
      await self.retryBusyV2(itemId: itemId, original: original)
    }
  }
  private func retryBusyV2(itemId: String, original: String) async {
    busyRetriesV2[itemId] = nil
    guard !stoppedV2, !suspendedV2 else { return }
    do { _ = try await restored(itemId: itemId, requestId: original) }
    catch { _ = await report(itemId, .waiting(.ownershipUnavailable)) }
  }
  private func selectPhysicalV2(_ lease: BackendArrivalBackgroundLeaseV2) throws {
    guard !stoppedV2, !suspendedV2, runningV2[lease.itemId]?.lease == lease, runningV2[lease.itemId]?.closing == nil,
      let permit = runningV2[lease.itemId]?.permit else { throw CancellationError() }
    try permit.withLaunch {}
    runningV2[lease.itemId]?.physical = true
  }
  private func invocationV2(_ definition: BackendArrivalBackgroundDefinition, ports: PortsV2) async throws -> BackendArrivalBackgroundInvocation {
    let paths = try await ports.paths()
    let command = try paths.invocation(definition.program, arguments: definition.args)
    let cwd = try paths.project(definition.cwd)
    guard command.executable.hasPrefix("/"), !command.executable.contains("\0") else { throw ArrivalFailure.unavailable }
    var environment: [String: String] = [:]
    for key in definition.env.keys.sorted() {
      guard let value = definition.env[key] else { throw BackendArrivalBackgroundFailure.invalidDefinition }
      switch value {
      case .literal(let value): environment[key] = value
      case .path(let path): environment[key] = try paths.project(path)
      case .secretRef(let reference):
        guard let value = try await ports.secret(reference), !value.contains("\0") else { throw ArrivalFailure.unavailable }
        environment[key] = value
      }
    }
    guard try await ports.execution.executableAvailable(command.executable, cwd: cwd),
      try await ports.execution.portsAvailable(definition.ports) else { throw ArrivalFailure.unavailable }
    // The actual final writer must independently compare its current definition/marks and invocation.
    guard try await ports.definitions().contains(definition) else { throw ArrivalFailure.identityMismatch }
    return .init(executable: command.executable, arguments: command.arguments, cwd: cwd,
      environment: environment, ports: definition.ports)
  }
  private func armV2(_ lease: BackendArrivalBackgroundLeaseV2, ports: PortsV2) {
    let timing = timing
    if let permit = runningV2[lease.itemId]?.permit {
      runningV2[lease.itemId]?.authorityObservation = Task { [weak self] in
        for await _ in permit.authorityLoss {
          guard !Task.isCancelled else { return }
          _ = await self?.endV2(lease, outcome: .waiting(.leaseLost))
          return
        }
      }
      runningV2[lease.itemId]?.exitObservation = Task { [weak self] in
        for await _ in permit.exits {
          guard !Task.isCancelled else { return }
          await self?.executionEndedV2(lease: lease)
          return
        }
      }
    }
    runningV2[lease.itemId]?.renewal = Task { [weak self] in
      while !Task.isCancelled {
        do { try await timing.sleep(BackendArrivalBackgroundTimingV2.renewMs) }
        catch { return }
        guard !Task.isCancelled, let self else { return }
        guard await self.renewV2(lease: lease) else { return }
      }
    }
    runningV2[lease.itemId]?.deadline = Task { [weak self] in
      while !Task.isCancelled {
        guard let self, let deadline = await self.deadlineV2(lease) else { return }
        do { try await timing.sleep(max(0, deadline - timing.now())) }
        catch { return }
        guard !Task.isCancelled else { return }
        if await self.expireV2(lease) { return }
      }
    }
  }
  private func deadlineV2(_ lease: BackendArrivalBackgroundLeaseV2) -> Int64? {
    guard let run = runningV2[lease.itemId], run.lease == lease else { return nil }
    return run.permit.monotonicDeadline
  }
  private func expireV2(_ lease: BackendArrivalBackgroundLeaseV2) async -> Bool {
    guard let deadline = deadlineV2(lease) else { return true }
    guard timing.now() >= deadline else { return false }
    _ = await endV2(lease, outcome: .waiting(.leaseLost))
    return true
  }
  /// Available to deterministic owner fixtures and the existing wake/event lifecycle. A read never renews.
  @discardableResult
  public func renewV2(lease: BackendArrivalBackgroundLeaseV2) async -> Bool {
    guard let ports = v2, !stoppedV2, let run = runningV2[lease.itemId], run.lease == lease else { return false }
    guard timing.now() < run.permit.monotonicDeadline else {
      _ = await endV2(lease, outcome: .waiting(.leaseLost))
      return false
    }
    guard renewingV2.insert(lease.leaseId).inserted else { return true }
    defer { renewingV2.remove(lease.leaseId) }
    do {
      let definitions = try await capture()
      guard let definition = definitions.first(where: { $0.itemId == lease.itemId }),
        BackendCloudBrainMemoryHash.bytes(try CloudWire.canonical(definition)) == lease.definitionHash,
        !stoppedV2, !suspendedV2, runningV2[lease.itemId]?.lease == lease else { throw CancellationError() }
      for _ in 0..<8 {
        let id = Self.operationV2(), sent = timing.now()
        guard timing.now() < run.permit.monotonicDeadline else { throw CancellationError() }
        do {
          let result = try await ports.lease.renew(lease, requestId: id, generation: generationsV2[lease.itemId] ?? "0")
          guard runningV2[lease.itemId]?.lease == lease else { return false }
          try acceptObservationV2(result, lease: lease)
          guard result.current, let expiry = result.expiresAt else {
            _ = await endV2(lease, outcome: .waiting(.leaseLost))
            return false
          }
          try run.permit.acknowledge(expiresAt: expiry, sentAt: sent)
          return true
        } catch {
          guard let generation = Self.conflictV2(error, request: id) else { throw error }
          try rememberV2(generation, item: lease.itemId)
          // A conflict proves no renewal. A fresh read confirms the same immutable owner before NEW work.
          let observation = try await ports.lease.isCurrent(lease, requestId: Self.operationV2())
          try acceptObservationV2(observation, lease: lease)
          guard observation.current else { throw CancellationError() }
        }
      }
      throw ArrivalFailure.unavailable
    } catch {
      _ = await endV2(lease, outcome: .waiting(.leaseLost))
      return false
    }
  }
  private func acceptObservationV2(_ result: BackendArrivalBackgroundObservationV2,
    lease: BackendArrivalBackgroundLeaseV2) throws {
    guard runningV2[lease.itemId]?.lease == lease,
      result.renewAfterMs == BackendArrivalBackgroundTimingV2.renewMs,
      result.current ? result.expiresAt != nil : result.expiresAt == nil else { throw ArrivalFailure.invalidWire }
    if result.current, let expiry = result.expiresAt, let run = runningV2[lease.itemId] {
      guard expiry >= run.permit.acknowledgedExpiresAt else { throw ArrivalFailure.invalidWire }
    }
    try rememberV2(result.generation, item: lease.itemId)
    if let running = result.running { ownersElsewhereV2[lease.itemId] = running }
  }
  private func rememberV2(_ value: String, item: String) throws {
    try BackendArrivalBackgroundWireV2.counter(value)
    let old = generationsV2[item] ?? "0"
    if value.count > old.count || (value.count == old.count && value >= old) { generationsV2[item] = value }
  }
  private nonisolated static func operationV2() -> String { UUID().uuidString.lowercased() }
  private nonisolated static func conflictV2(_ error: Error, request: String) -> String? {
    guard case ArrivalFailure.remote(409, let detail) = error, detail.code == "generation_changed",
      detail.requestId == request, let generation = detail.currentGeneration else { return nil }
    return String(generation.value)
  }
  private func releaseV2(_ lease: BackendArrivalBackgroundLeaseV2, ports: PortsV2) async throws {
    for _ in 0..<8 {
      let id = Self.operationV2()
      do {
        let result = try await ports.lease.release(lease, requestId: id, generation: generationsV2[lease.itemId] ?? "0")
        try rememberV2(result.generation, item: lease.itemId)
        return // false is also a completed mutation; this exact exited receipt owns nothing now.
      } catch {
        guard let generation = Self.conflictV2(error, request: id) else { throw error }
        try rememberV2(generation, item: lease.itemId)
      }
    }
    throw ArrivalFailure.unavailable
  }
  private func endV2(_ lease: BackendArrivalBackgroundLeaseV2, outcome: Outcome,
    retainRenewal: Bool = false) async -> Outcome {
    guard var run = runningV2[lease.itemId], run.lease == lease else { return outcome }
    run.permit.invalidate()
    if !retainRenewal {
      run.deadline?.cancel()
      run.renewal?.cancel()
    }
    if let closing = run.closing { return await closing.value }
    run.launch?.cancel()
    let closing = Task { await self.confirmAndReleaseV2(lease, outcome: outcome) }
    run.closing = closing
    runningV2[lease.itemId] = run
    return await closing.value
  }
  private func confirmAndReleaseV2(_ lease: BackendArrivalBackgroundLeaseV2, outcome: Outcome) async -> Outcome {
    guard let ports = v2, let run = runningV2[lease.itemId], run.lease == lease else { return outcome }
    do {
      if !run.exitConfirmed {
        // Fence before awaiting a lost/hung acknowledgement. Every later final launch is already
        // denied by the invalid permit, and the actual owner confirms its same retained reservation.
        var fencedEarly = false
        if run.physical {
          try await ports.execution.fenceAndConfirmExitV2(lease: lease)
          fencedEarly = true
        } else if let confirm = run.permit.registeredExecutionFence {
          try await confirm()
          fencedEarly = true
        }
        if let launch = run.launch {
          switch await launch.result {
          case .success(.managed(let managed)):
            if !fencedEarly {
              if let confirm = managed.fenceAndConfirmExit { try await confirm() }
              else if case .running = managed.outcome { throw ArrivalFailure.unavailable }
            }
          case .success(.physical(.notStarted)): break
          case .success(.physical(.started)):
            if !fencedEarly { try await ports.execution.fenceAndConfirmExitV2(lease: lease) }
          case .failure:
            if !fencedEarly, runningV2[lease.itemId]?.managedUncertain == true {
              // A throwing managed owner supplied no exit authority. Retain the claim; never guess absence.
              throw ArrivalFailure.unavailable
            }
          }
        }
        guard runningV2[lease.itemId]?.lease == lease else { return outcome }
        runningV2[lease.itemId]?.exitConfirmed = true
        run.permit.confirmedAbsent()
      }
      try await releaseV2(lease, ports: ports)
      guard runningV2[lease.itemId]?.lease == lease else { return outcome }
      runningV2[lease.itemId]?.renewal?.cancel()
      runningV2[lease.itemId]?.deadline?.cancel()
      runningV2[lease.itemId]?.exitObservation?.cancel()
      runningV2[lease.itemId]?.authorityObservation?.cancel()
      runningV2[lease.itemId] = nil
      return await report(lease.itemId, outcome)
    } catch {
      guard runningV2[lease.itemId]?.lease == lease else { return outcome }
      runningV2[lease.itemId]?.closing = nil
      let waiting: Outcome = .waiting(runningV2[lease.itemId]?.exitConfirmed == true ? .releaseUnconfirmed : .startUnconfirmed)
      runningV2[lease.itemId]?.outcome = waiting
      return await report(lease.itemId, waiting)
    }
  }
  /// Only a complete verified account catalog may retire this attachment's travelled definitions.
  public func retainV2(itemIds: Set<String>) async {
    for id in Array(busyRetriesV2.keys) where !itemIds.contains(id) {
      busyRetriesV2.removeValue(forKey: id)?.cancel()
      ownersElsewhereV2[id] = nil
    }
    let removed = runningV2.values.filter { !itemIds.contains($0.lease.itemId) }
    for run in removed { run.permit.invalidate() }
    for run in removed { _ = await endV2(run.lease, outcome: .waiting(.disabled)) }
  }
  /// Called by the exact owner exit callback; confirmation is still required before release.
  public func executionEndedV2(lease: BackendArrivalBackgroundLeaseV2) async {
    _ = await endV2(lease, outcome: .waiting(.startFailed))
  }
  public func suspendV2() async {
    suspendedV2 = true
    let retries = Array(busyRetriesV2.values)
    busyRetriesV2.removeAll()
    for task in retries { task.cancel() }
    let leases = runningV2.values.map(\.lease)
    // Invalidate all launch callbacks before awaiting the first physical owner's confirmation.
    for run in runningV2.values { run.permit.invalidate() }
    for lease in leases { _ = await endV2(lease, outcome: .waiting(.leaseLost)) }
    for task in retries { await task.value }
  }
  public func resumeV2() {
    if !stoppedV2 { suspendedV2 = false }
  }
  public func stopV2() async {
    stoppedV2 = true
    let tasks = runningV2.values.flatMap { [$0.renewal, $0.deadline, $0.exitObservation, $0.authorityObservation].compactMap { $0 } }
    for task in tasks { task.cancel() }
    await suspendV2()
    for task in tasks { await task.value }
  }
}
