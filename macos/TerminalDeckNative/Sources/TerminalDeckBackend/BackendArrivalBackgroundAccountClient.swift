import Foundation
import TerminalDeckNativeCore
/// This gate revokes local execution; it never grants or renews durable ownership.
/// Only the signed account client creates it, and only a validated acquired receipt binds it.
final class BackendArrivalBackgroundAccountAuthorityV2: @unchecked Sendable {
  private let lock = NSRecursiveLock()
  private var active = true
  private var lost: [String: BackendArrivalBackgroundLeaseV2] = [:]
  private var observers: [UUID: (BackendArrivalBackgroundLeaseV2, @Sendable () -> Void)] = [:]
  func withAuthority<T>(_ operation: () throws -> T) throws -> T {
    try lock.withLock {
      guard active else { throw CancellationError() }
      return try operation()
    }
  }
  func observe(_ lease: BackendArrivalBackgroundLeaseV2, changed: @escaping @Sendable () -> Void) -> UUID {
    let id = UUID()
    let alreadyLost = lock.withLock { () -> Bool in
      guard active, self.lost[lease.leaseId] != lease else { return true }
      observers[id] = (lease, changed)
      return false
    }
    if alreadyLost { changed() }
    return id
  }
  func remove(_ id: UUID) { _ = lock.withLock { observers.removeValue(forKey: id) } }
  func invalidate(lease: BackendArrivalBackgroundLeaseV2? = nil) {
    let callbacks = lock.withLock { () -> [@Sendable () -> Void] in
      if let lease { lost[lease.leaseId] = lease }
      else { active = false }
      let selected = observers.filter { lease == nil || $0.value.0 == lease }
      for id in selected.keys { observers[id] = nil }
      return selected.values.map { $0.1 }
    }
    // No client lock crosses an owner's final launch lock or an await.
    for changed in callbacks { changed() }
  }
}

/// A request-scoped handoff, not authority by TaskLocal presence. The concrete signed client
/// binds its real revocation gate after validating the service receipt; an absent binding refuses launch.
enum BackendArrivalBackgroundClaimContextV2 {
  final class Binding: @unchecked Sendable {
    private let lock = NSLock()
    private var value: BackendArrivalBackgroundAccountAuthorityV2?
    func bind(_ authority: BackendArrivalBackgroundAccountAuthorityV2) { lock.withLock { value = authority } }
    var authority: BackendArrivalBackgroundAccountAuthorityV2? { lock.withLock { value } }
  }
  @TaskLocal static var current: Binding?
}

/// Only the Core adapter chooses a URL, signs the existing account/device proof and applies entitlement.
/// This client never selects an account from a request body or owns a second transport.
public actor BackendArrivalBackgroundAccountClient: BackendArrivalBackgroundClaimsV2 {
  public typealias Wire = @Sendable (ArrivalBackgroundOperation, CloudValue) async throws -> CloudValue
  private let deviceId: String
  private let wire: Wire
  private let current: @Sendable () async throws -> Void
  private var stopped = false
  private let authority = BackendArrivalBackgroundAccountAuthorityV2()
  private var pending: [UUID: Task<CloudValue, Error>] = [:]
  public init(deviceId: String, current: @escaping @Sendable () async throws -> Void,
    wire: @escaping Wire) throws {
    try CloudArrivalWire.uuid(deviceId)
    self.deviceId = deviceId
    self.current = current
    self.wire = wire
  }
  public func claim(itemId: String, deviceId: String, requestId: String,
    definitionHash: String, generation: String) async throws -> BackendArrivalBackgroundClaimV2 {
    try BackendArrivalBackgroundWireV2.item(itemId)
    guard deviceId == self.deviceId else { throw ArrivalFailure.identityMismatch }
    try CloudArrivalWire.hash(definitionHash)
    try CloudArrivalWire.uuid(requestId)
    try BackendArrivalBackgroundWireV2.counter(generation)
    let body = CloudValue(.object([.init("itemId", .string(itemId)), .init("deviceId", .string(deviceId)),
      .init("requestId", .string(requestId)), .init("definitionHash", .string(definitionHash)),
      .init("generation", .string(generation))]))
    let value = try await send(.claim, body: body, id: requestId)
    let raw = value.raw
    try BackendArrivalBackgroundWireV2.envelope(raw, id: requestId,
      allowed: ["v", "requestId", "acquired", "lease", "since", "expiresAt", "renewAfterMs", "running", "generation"])
    let next = try BackendArrivalBackgroundWireV2.generation(raw)
    guard let acquired = raw["acquired"].bool else { throw ArrivalFailure.invalidWire }
    if acquired {
      try BackendArrivalBackgroundWireV2.advance(from: generation, to: next)
      guard raw["running"] == .missing else { throw ArrivalFailure.invalidWire }
      let lease = try BackendArrivalBackgroundWireV2.lease(raw["lease"])
      guard lease.itemId == itemId, lease.deviceId == deviceId, lease.requestId == requestId,
        lease.definitionHash == definitionHash else { throw ArrivalFailure.identityMismatch }
      let since = try BackendArrivalBackgroundWireV2.time(raw["since"])
      let expiry = try BackendArrivalBackgroundWireV2.time(raw["expiresAt"])
      guard expiry - since == BackendArrivalBackgroundTimingV2.lapseMs else { throw ArrivalFailure.invalidWire }
      let renew = try BackendArrivalBackgroundWireV2.renew(raw["renewAfterMs"])
      BackendArrivalBackgroundClaimContextV2.current?.bind(authority)
      return .acquired(lease: lease, since: since, expiresAt: expiry, renewAfterMs: renew, generation: next)
    }
    try BackendArrivalBackgroundWireV2.advance(from: generation, to: next)
    guard ["lease", "since", "expiresAt", "renewAfterMs"].allSatisfy({ raw[$0] == .missing }) else {
      throw ArrivalFailure.invalidWire
    }
    return .busy(running: try BackendArrivalBackgroundWireV2.running(raw["running"]), generation: next)
  }
  public func renew(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
    generation: String) async throws -> BackendArrivalBackgroundObservationV2 {
    try await observation(.renew, lease: lease, requestId: requestId, generation: generation)
  }
  public func isCurrent(_ lease: BackendArrivalBackgroundLeaseV2,
    requestId: String) async throws -> BackendArrivalBackgroundObservationV2 {
    try await observation(.isCurrent, lease: lease, requestId: requestId, generation: nil)
  }
  public func release(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
    generation: String) async throws -> BackendArrivalBackgroundReleaseV2 {
    let body = try receipt(lease, requestId: requestId, generation: generation)
    let raw = try await send(.release, body: body, id: requestId).raw
    try BackendArrivalBackgroundWireV2.envelope(raw, id: requestId,
      allowed: ["v", "requestId", "released", "generation"])
    guard let released = raw["released"].bool else { throw ArrivalFailure.invalidWire }
    let next = try BackendArrivalBackgroundWireV2.generation(raw)
    try BackendArrivalBackgroundWireV2.advance(from: generation, to: next)
    authority.invalidate(lease: lease)
    return .init(released: released, generation: next)
  }
  private func observation(_ operation: ArrivalBackgroundOperation, lease: BackendArrivalBackgroundLeaseV2,
    requestId: String, generation: String?) async throws -> BackendArrivalBackgroundObservationV2 {
    let body = try receipt(lease, requestId: requestId, generation: generation)
    let raw = try await send(operation, body: body, id: requestId).raw
    try BackendArrivalBackgroundWireV2.envelope(raw, id: requestId,
      allowed: ["v", "requestId", "current", "expiresAt", "renewAfterMs", "generation", "running"])
    guard let current = raw["current"].bool else { throw ArrivalFailure.invalidWire }
    let expiry: Int64?
    if current {
      expiry = try BackendArrivalBackgroundWireV2.time(raw["expiresAt"])
      guard raw["running"] == .missing else { throw ArrivalFailure.invalidWire }
    } else {
      guard raw["expiresAt"] == .null else { throw ArrivalFailure.invalidWire }
      expiry = nil
    }
    let next = try BackendArrivalBackgroundWireV2.generation(raw)
    if let generation { try BackendArrivalBackgroundWireV2.advance(from: generation, to: next) }
    let running = raw["running"] == .missing ? nil : try BackendArrivalBackgroundWireV2.running(raw["running"])
    if !current { authority.invalidate(lease: lease) }
    return .init(current: current, expiresAt: expiry,
      renewAfterMs: try BackendArrivalBackgroundWireV2.renew(raw["renewAfterMs"]),
      generation: next, running: running)
  }
  private func receipt(_ lease: BackendArrivalBackgroundLeaseV2, requestId: String,
    generation: String?) throws -> CloudValue {
    try BackendArrivalBackgroundWireV2.validate(lease)
    guard lease.deviceId == deviceId else { throw ArrivalFailure.identityMismatch }
    try CloudArrivalWire.uuid(requestId)
    // Operation UUIDs never reuse the original claim UUID.
    guard requestId != lease.requestId else { throw ArrivalFailure.invalidWire }
    let receipt = try JSONDecoder().decode(CloudValue.self, from: CloudWire.canonical(lease))
    var fields: [NativeRPCValue.Field] = [.init("requestId", .string(requestId)), .init("lease", receipt.raw)]
    if let generation {
      try BackendArrivalBackgroundWireV2.counter(generation)
      fields.append(.init("generation", .string(generation)))
    }
    return CloudValue(.object(fields))
  }
  private func send(_ operation: ArrivalBackgroundOperation, body: CloudValue, id: String) async throws -> CloudValue {
    guard !stopped else { throw CancellationError() }
    try Task.checkCancellation()
    try await checkCurrent()
    guard !stopped else { throw CancellationError() }
    let token = UUID(), wire = wire
    // This is an exact transport retry only. A conflict is handled as new work by the lifecycle.
    let task = Task<CloudValue, Error> {
      do { return try await wire(operation, body) }
      catch {
        try Task.checkCancellation()
        if case ArrivalFailure.remote(_, let detail) = error, detail.requestId != id { throw ArrivalFailure.identityMismatch }
        guard Self.retryable(error) else { throw error }
        try await self.checkCurrent()
        return try await wire(operation, body)
      }
    }
    pending[token] = task
    defer { pending[token] = nil }
    do {
      let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
      try await checkCurrent()
      guard !stopped else { throw CancellationError() }
      guard value.raw["requestId"].string == id else { throw ArrivalFailure.identityMismatch }
      return value
    } catch {
      if Self.removesAuthority(error) { authority.invalidate() }
      throw error
    }
  }
  private func checkCurrent() async throws {
    guard !stopped else { throw CancellationError() }
    do { try await current() }
    catch {
      if !Task.isCancelled { authority.invalidate() }
      throw error
    }
    guard !stopped else { throw CancellationError() }
    try authority.withAuthority {}
  }
  private nonisolated static func removesAuthority(_ error: Error) -> Bool {
    if case ArrivalFailure.remote(let status, _) = error { return [401, 403, 404, 410].contains(status) }
    if let failure = error as? ArrivalFailure { return failure == .featureDisabled || failure == .identityMismatch }
    return false
  }
  private nonisolated static func retryable(_ error: Error) -> Bool {
    if removesAuthority(error) { return false }
    if case ArrivalFailure.remote(_, let detail) = error { return detail.retryable }
    if let url = error as? URLError { return url.code != .cancelled }
    return false
  }
  /// Drains only this client's requests, never the shared account transport or another attachment.
  public func stop() async {
    stopped = true
    authority.invalidate()
    let tasks = Array(pending.values)
    for task in tasks { task.cancel() }
    for task in tasks { _ = await task.result }
    pending.removeAll()
  }
}
// Parsing is deliberately independent of permissive Codable defaults and floating-point counter coercion.
enum BackendArrivalBackgroundWireV2 {
  static func counter(_ value: String, positive: Bool = false) throws {
    guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
      value == "0" || !value.hasPrefix("0"), let number = Int64(value), number >= (positive ? 1 : 0) else {
      throw ArrivalFailure.invalidWire
    }
  }
  static func advance(from old: String, to next: String) throws {
    try counter(old)
    try counter(next)
    guard let previous = Int64(old), let current = Int64(next), previous < Int64.max,
      current == previous + 1 else { throw ArrivalFailure.invalidWire }
  }
  static func item(_ value: String) throws {
    guard !value.isEmpty, !value.contains("\0"), value.utf8.count <= CloudArrivalWire.maximumControlBytes else {
      throw ArrivalFailure.invalidWire
    }
  }
  static func keys(_ raw: NativeRPCValue, allowed: Set<String>) throws {
    guard case .object(let fields) = raw, Set(fields.map(\.key)).count == fields.count,
      Set(fields.map(\.key)).isSubset(of: allowed) else { throw ArrivalFailure.invalidWire }
  }
  static func envelope(_ raw: NativeRPCValue, id: String, allowed: Set<String>) throws {
    try keys(raw, allowed: allowed)
    guard raw["v"].number == 2, raw["requestId"].string == id else { throw ArrivalFailure.invalidWire }
  }
  static func generation(_ raw: NativeRPCValue) throws -> String {
    guard let value = raw["generation"].string else { throw ArrivalFailure.invalidWire }
    try counter(value)
    return value
  }
  static func time(_ value: NativeRPCValue) throws -> Int64 {
    guard let number = value.number, number.isFinite, number >= 0, number <= 9_007_199_254_740_991,
      number.rounded(.towardZero) == number else { throw ArrivalFailure.invalidWire }
    return Int64(number)
  }
  static func renew(_ value: NativeRPCValue) throws -> Int64 {
    let number = try time(value)
    guard number == BackendArrivalBackgroundTimingV2.renewMs else { throw ArrivalFailure.invalidWire }
    return number
  }
  static func validate(_ value: BackendArrivalBackgroundLeaseV2) throws {
    try CloudArrivalWire.uuid(value.leaseId)
    try CloudArrivalWire.uuid(value.deviceId)
    try CloudArrivalWire.uuid(value.requestId)
    try CloudArrivalWire.hash(value.definitionHash)
    try item(value.itemId)
    try counter(value.fence, positive: true)
  }
  static func lease(_ raw: NativeRPCValue) throws -> BackendArrivalBackgroundLeaseV2 {
    try keys(raw, allowed: ["leaseId", "itemId", "deviceId", "requestId", "definitionHash", "fence"])
    let result = try JSONDecoder().decode(BackendArrivalBackgroundLeaseV2.self, from: CloudWire.canonical(CloudValue(raw)))
    try validate(result)
    return result
  }
  static func running(_ raw: NativeRPCValue) throws -> BackendArrivalBackgroundRunningV2 {
    try keys(raw, allowed: ["deviceId", "deviceName", "since", "expiresAt"])
    guard let device = raw["deviceId"].string, let name = raw["deviceName"].string,
      !name.isEmpty, !name.contains("\0") else { throw ArrivalFailure.invalidWire }
    try CloudArrivalWire.uuid(device)
    let since = try time(raw["since"]), expiry = try time(raw["expiresAt"])
    guard expiry > since else { throw ArrivalFailure.invalidWire }
    return .init(deviceId: device, deviceName: name, since: since, expiresAt: expiry)
  }
}
/// ContinuousClock includes sleep. No authority is derived from a wall-clock revision or local lease.
public struct BackendArrivalBackgroundTimingV2: Sendable {
  public static let renewMs: Int64 = 30_000
  public static let lapseMs: Int64 = 180_000
  public static let stopMarginMs: Int64 = 5_000
  public let now: @Sendable () -> Int64
  public let wall: @Sendable () -> Int64
  public let sleep: @Sendable (Int64) async throws -> Void
  public init(now: @escaping @Sendable () -> Int64, wall: @escaping @Sendable () -> Int64,
    sleep: @escaping @Sendable (Int64) async throws -> Void) {
    self.now = now
    self.wall = wall
    self.sleep = sleep
  }
  private static let origin = ContinuousClock.now
  public static let live = Self(now: {
    let elapsed = origin.duration(to: ContinuousClock.now).components
    return elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
  }, wall: { Int64(Date().timeIntervalSince1970 * 1_000) }, sleep: { ms in
    try await ContinuousClock().sleep(for: .milliseconds(max(0, ms)))
  })
}
/// Optional introspection for the real physical owner to arm/rearm its own expiry and wake fence.
/// A wrapper must forward this capability as well as withLaunch; a missing capability is unavailable.
public protocol BackendArrivalBackgroundPhysicalPermitV2: BackendArrivalBackgroundLaunchPermit {
  var lease: BackendArrivalBackgroundLeaseV2 { get }
  var monotonicDeadline: Int64 { get }
  var acknowledgedExpiresAt: Int64 { get }
  var remainingMilliseconds: Int64 { get }
  func observeDeadline(_ changed: @escaping @Sendable () -> Void) -> UUID
  func removeDeadlineObserver(_ token: UUID)
  /// The actual owner signals its observed exit. The coordinator independently confirms before release.
  func executionEnded()
  /// Bind the actual run reservation before a managed owner performs any final launch.
  func registerExecutionFence(_ fence: @escaping @Sendable () async throws -> Void) throws
}
/// The executor must retain this same capability at every final spawn/task/session callback.
/// A private lock serializes final launch with invalidation; the service receipt remains the authority.
public final class BackendArrivalBackgroundPermitV2: BackendArrivalBackgroundPhysicalPermitV2, @unchecked Sendable {
  public let lease: BackendArrivalBackgroundLeaseV2
  private let lock = NSRecursiveLock()
  private let timing: BackendArrivalBackgroundTimingV2
  private var expiry: Int64
  private var deadline: Int64
  private var active = true
  private var requiresManagedFence = false
  private var executionFence: (@Sendable () async throws -> Void)?
  private let accountAuthority: BackendArrivalBackgroundAccountAuthorityV2?
  private var accountObserver: UUID?
  let authorityLoss: AsyncStream<Void>
  private let authorityNotice: AsyncStream<Void>.Continuation
  private var observers: [UUID: @Sendable () -> Void] = [:]
  let exits: AsyncStream<Void>
  private let exitNotice: AsyncStream<Void>.Continuation
  init(lease: BackendArrivalBackgroundLeaseV2, expiresAt: Int64, sentAt: Int64,
    timing: BackendArrivalBackgroundTimingV2, authority: BackendArrivalBackgroundAccountAuthorityV2? = nil) throws {
    try BackendArrivalBackgroundWireV2.validate(lease)
    self.lease = lease
    self.expiry = expiresAt
    self.timing = timing
    self.accountAuthority = authority
    let loss = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    authorityLoss = loss.stream
    authorityNotice = loss.continuation
    let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    exits = pair.stream
    exitNotice = pair.continuation
    // Service mutation happens after send. Starting the lapse at send subtracts all transit/queue time.
    deadline = try Self.deadline(sentAt: sentAt, expiresAt: expiresAt, timing: timing)
    guard timing.now() < deadline else { throw ArrivalFailure.unavailable }
    if let authority {
      accountObserver = authority.observe(lease) { [weak self] in
        self?.invalidate()
        self?.authorityNotice.yield(())
        self?.authorityNotice.finish()
      }
      try withLaunch {}
    }
  }
  public func executionEnded() { exitNotice.yield(())
    exitNotice.finish() }
  deinit {
    if let accountObserver { accountAuthority?.remove(accountObserver) }
    authorityNotice.finish()
    exitNotice.finish()
  }
  public var monotonicDeadline: Int64 { lock.withLock { deadline } }
  public var acknowledgedExpiresAt: Int64 { lock.withLock { expiry } }
  public var remainingMilliseconds: Int64 { lock.withLock { active ? max(0, deadline - timing.now()) : 0 } }
  public func observeDeadline(_ changed: @escaping @Sendable () -> Void) -> UUID {
    let token = UUID()
    lock.withLock { observers[token] = changed }
    changed()
    return token
  }
  public func removeDeadlineObserver(_ token: UUID) { _ = lock.withLock { observers.removeValue(forKey: token) } }
  public func withLaunch<T>(_ operation: () throws -> T) throws -> T {
    try lock.withLock {
      guard active, timing.now() < deadline, !Task.isCancelled,
        !requiresManagedFence || executionFence != nil else { throw CancellationError() }
      if let accountAuthority { return try accountAuthority.withAuthority(operation) }
      return try operation()
    }
  }
  func requireManagedFence() throws {
    try lock.withLock {
      guard active, timing.now() < deadline else { throw CancellationError() }
      requiresManagedFence = true
    }
  }
  func managedAbsent() throws {
    try lock.withLock {
      guard executionFence == nil else { throw ArrivalFailure.invalidWire }
      requiresManagedFence = false
    }
  }
  public func registerExecutionFence(_ fence: @escaping @Sendable () async throws -> Void) throws {
    try lock.withLock {
      guard active, timing.now() < deadline, !Task.isCancelled, executionFence == nil else { throw CancellationError() }
      executionFence = fence
    }
  }
  var registeredExecutionFence: (@Sendable () async throws -> Void)? { lock.withLock { executionFence } }
  func confirmedAbsent() {
    lock.withLock {
      observers.removeAll()
      executionFence = nil
    }
    if let accountObserver { accountAuthority?.remove(accountObserver) }
    authorityNotice.finish()
    exitNotice.finish()
  }
  private static func deadline(sentAt: Int64, expiresAt: Int64, timing: BackendArrivalBackgroundTimingV2) throws -> Int64 {
    // The send-time bound does not assume synchronized clocks. A clock-ahead wall estimate may
    // shorten it further, but a clock-behind estimate can never extend the service-relative bound.
    let now = timing.now(), wall = timing.wall()
    guard sentAt >= 0, now >= sentAt, expiresAt >= 0, expiresAt <= 9_007_199_254_740_991,
      wall >= 0, wall <= 9_007_199_254_740_991 else { throw ArrivalFailure.invalidWire }
    let sentBound = sentAt.addingReportingOverflow(BackendArrivalBackgroundTimingV2.lapseMs)
    guard !sentBound.overflow else { throw ArrivalFailure.invalidWire }
    let wallRemaining = max(0, expiresAt - wall)
    let wallBound = now.addingReportingOverflow(wallRemaining)
    return min(sentBound.partialValue, wallBound.overflow ? sentBound.partialValue : wallBound.partialValue)
      - BackendArrivalBackgroundTimingV2.stopMarginMs
  }
  func acknowledge(expiresAt: Int64, sentAt: Int64) throws {
    let callbacks = try lock.withLock { () -> [@Sendable () -> Void] in
      guard timing.now() < deadline else { throw CancellationError() }
      // Equal/older receipts are historical evidence, never an extension. A fenced launch stays
      // fenced even if ownership is renewed while its uncertain child is being confirmed absent.
      guard expiresAt > expiry else { throw ArrivalFailure.invalidWire }
      let next = try Self.deadline(sentAt: sentAt, expiresAt: expiresAt, timing: timing)
      guard timing.now() < next else { throw CancellationError() }
      expiry = expiresAt
      deadline = next
      return Array(observers.values)
    }
    for changed in callbacks { changed() }
  }
  public func invalidate() {
    let callbacks = lock.withLock { () -> [@Sendable () -> Void] in
      guard active else { return [] }
      active = false
      return Array(observers.values)
    }
    for changed in callbacks { changed() }
  }
}
