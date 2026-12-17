import Darwin
import Foundation
import TerminalDeckNativeCore

/// The retained files graph's adapter to real writers. Reservation handles retain only actual
/// writer/registry capabilities; revisions, marks and bytes remain in their existing owners.
public final class BackendArrivalB1FileAuthority: @unchecked Sendable {
  public struct Binding: Sendable {
    public let ownerId: UUID
    public let roots: [URL]
    /// The real owner resolves identity and destination; the authority never guesses an owner
    /// from a filename. Registrations without this capability remain capture-only.
    public let resolveDestination: (@Sendable (ArrivalEntry) throws -> URL)?
    public let validateEntry: (@Sendable (ArrivalEntry?) throws -> Void)?
    /// Pure capability/connection facts only. Mutable owner state is read after acquisition.
    public let preflight: @Sendable () throws -> Void
    public let registry: BackendPROJRegistry?
    public let projectIds: [String]
    public let expectedRootRevision: String?
    public let additionalLifetimes: [CloudArrivalWriteLifetime]
    public let exclusion: Exclusion
    public let additionalExclusions: [Exclusion]
    public let account: CloudArrivalWriteLifetime?
    public let attachment: CloudArrivalWriteLifetime?
    public let check: @Sendable () throws -> Void
    public init(roots: [URL], exclusion: Exclusion, additionalExclusions: [Exclusion] = [], account: CloudArrivalWriteLifetime? = nil,
      attachment: CloudArrivalWriteLifetime? = nil, ownerId: UUID? = nil,
      resolveDestination: (@Sendable (ArrivalEntry) throws -> URL)? = nil,
      validateEntry: (@Sendable (ArrivalEntry?) throws -> Void)? = nil,
      registry: BackendPROJRegistry? = nil, projectIds: [String] = [], expectedRootRevision: String? = nil,
      additionalLifetimes: [CloudArrivalWriteLifetime] = [], preflight: @escaping @Sendable () throws -> Void = {},
      check: @escaping @Sendable () throws -> Void) {
      self.preflight = preflight
      self.ownerId = ownerId ?? exclusion.id
      self.resolveDestination = resolveDestination
      self.validateEntry = validateEntry
      self.registry = registry
      self.projectIds = Array(Set(projectIds)).sorted()
      self.expectedRootRevision = expectedRootRevision
      self.additionalLifetimes = additionalLifetimes
      self.roots = roots
      self.exclusion = exclusion
      var seen: Set<UUID> = [exclusion.id]
      self.additionalExclusions = additionalExclusions.filter { seen.insert($0.id).inserted }
      self.account = account; self.attachment = attachment
      self.check = check
    }
    func withExclusive<T>(_ operation: () throws -> T) throws -> T {
      let gates = ([exclusion] + additionalExclusions).sorted { $0.id.uuidString < $1.id.uuidString }
      func acquire(_ index: Int) throws -> T {
        if index == gates.count { return try operation() }
        return try gates[index].withExclusive { try acquire(index + 1) }
      }
      return try acquire(0)
    }
  }

  /// Ordinary actor jobs mark this same gate busy across their awaits. A synchronous Arrival
  /// operation never waits for one of those jobs while holding a lifetime lock.
  public final class Exclusion: @unchecked Sendable {
    private let lock = NSLock()
    fileprivate let id = UUID()
    private var ordinary = 0
    private var reservation: UUID?
    private var waiting: [CheckedContinuation<Void, Never>] = []
    public init() {}
    public func enterOrdinary() async {
      await withCheckedContinuation { continuation in
        let ready = lock.withLock {
          if reservation != nil { waiting.append(continuation); return false }
          ordinary += 1
          return true
        }
        if ready { continuation.resume() }
      }
    }
    public func left() { lock.withLock { if ordinary > 0 { ordinary -= 1 } } }
    public func withExclusive<T>(_ operation: () throws -> T) throws -> T {
      try lock.withLock {
        guard ordinary == 0, reservation == nil else { throw ArrivalReceiveFailure.ownerBusy }
        return try operation()
      }
    }
    fileprivate func reserve() throws -> UUID {
      try lock.withLock {
        guard ordinary == 0, reservation == nil else { throw ArrivalReceiveFailure.ownerBusy }
        let id = UUID(); reservation = id; return id
      }
    }
    fileprivate func release(_ id: UUID) {
      let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
        guard reservation == id else { return [] }
        reservation = nil
        let pending = waiting; waiting.removeAll()
        ordinary += pending.count
        return pending
      }
      for continuation in pending { continuation.resume() }
    }
  }

  public struct OwnerAccess: Sendable {
    public let id: UUID
    public let account: CloudArrivalWriteLifetime
    public let generation: CloudArrivalWriteLifetime
    public let attachment: CloudArrivalWriteLifetime?
    public let kinds: Set<String>
    public let check: @Sendable () throws -> Void
    public let target: @Sendable (ArrivalEntry) throws -> ArrivalPlacementDestination
    public let choice: @Sendable (ArrivalEntry) throws -> Bool
    public let exclusion: Exclusion?
    public let requiresRootReservation: Bool
    public init(id: UUID, account: CloudArrivalWriteLifetime, generation: CloudArrivalWriteLifetime, attachment: CloudArrivalWriteLifetime? = nil, kinds: Set<String>,
      check: @escaping @Sendable () throws -> Void, target: @escaping @Sendable (ArrivalEntry) throws -> ArrivalPlacementDestination,
      choice: @escaping @Sendable (ArrivalEntry) throws -> Bool,
      exclusion: Exclusion? = nil, requiresRootReservation: Bool = false) {
      self.exclusion = exclusion
      self.requiresRootReservation = requiresRootReservation
      self.id = id; self.account = account; self.generation = generation; self.attachment = attachment; self.kinds = kinds
      self.check = check; self.target = target; self.choice = choice
    }
  }
  static func withKeeperMutation<T>(lease: BackendArrivalW8Delete.Lease, access: OwnerAccess, operation: () throws -> T) throws -> T {
    guard lease.account === access.account else { throw ArrivalFailure.identityMismatch }
    if let witness = commitScope {
      try witness.withHeld {
        guard !witness.lifetimes.contains(where: { $0 === lease.account }) else { throw ArrivalFailure.unavailable }
      }
    }
    return try lease.withMutation {
      try withAcquiredScope([lease.account]) {
        try withMutation(account: access.account, attachment: access.generation) {
          if let attachment = access.attachment { return try withMutation(account: attachment, operation: operation) }
          return try operation()
        }
      }
    }
  }

  /// A synchronous acquisition witness expires when its owner callback returns. An unstructured
  /// child task may inherit TaskLocals; inheritance alone must never outlive the actual lock.
  public final class CommitScope: @unchecked Sendable {
    fileprivate let lifetimes: [CloudArrivalWriteLifetime]
    private let lock = NSRecursiveLock()
    private var active = true
    fileprivate init(lifetimes: [CloudArrivalWriteLifetime]) { self.lifetimes = lifetimes }
    fileprivate func withHeld<T>(_ operation: () throws -> T) throws -> T {
      try lock.withLock {
        guard active else { throw CancellationError() }
        return try operation()
      }
    }
    fileprivate func finish() { lock.withLock { active = false } }
  }
  @TaskLocal private static var commitScope: CommitScope?

  private static func withAcquiredScope<T>(_ lifetimes: [CloudArrivalWriteLifetime], operation: () throws -> T) throws -> T {
    let witness = CommitScope(lifetimes: lifetimes)
    return try witness.withHeld {
      defer { witness.finish() }
      return try $commitScope.withValue(witness, operation: operation)
    }
  }

  /// Skip only locks demonstrably held by this synchronous callback, including transitive
  /// callbacks. No blocking in-process lock or acquisition tag crosses an await.
  public static func withMutation<T>(account: CloudArrivalWriteLifetime,
    attachment: CloudArrivalWriteLifetime? = nil, operation: () throws -> T) throws -> T {
    try Task.checkCancellation()
    let requested = [account] + (attachment.map { [$0] } ?? [])
    func run(held: [CloudArrivalWriteLifetime]) throws -> T {
      let needed = requested.reduce(into: [CloudArrivalWriteLifetime]()) { result, lifetime in
        if !held.contains(where: { $0 === lifetime }), !result.contains(where: { $0 === lifetime }) { result.append(lifetime) }
      }
      func acquire(_ index: Int) throws -> T {
        if index == needed.count { return try withAcquiredScope(held + needed, operation: operation) }
        return try needed[index].withMutation { try acquire(index + 1) }
      }
      return try acquire(0)
    }
    if let witness = commitScope { return try witness.withHeld { try run(held: witness.lifetimes) } }
    return try run(held: [])
  }

  public final class Reservation: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptors: [Int32]
    public let orderedKeys: [String]
    fileprivate init(descriptors: [Int32], keys: [String]) { self.descriptors = descriptors; orderedKeys = keys }
    fileprivate func release() {
      let opened = lock.withLock { let value = descriptors; descriptors.removeAll(); return value }
      for fd in opened.reversed() { _ = flock(fd, LOCK_UN); Darwin.close(fd) }
    }
    deinit { release() }
  }

  public struct Locks: Sendable {
    public let directory: URL
    /// Locks are deliberately shared by copies and the keeper host for this user. They carry
    /// no content or account state, and no file is opened at construction/off-service time.
    public init(directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("td-file-writers-" + String(getuid()), isDirectory: true)) {
      self.directory = directory
    }
    public func reserve(_ roots: [URL], arrival: Bool) throws -> Reservation {
      guard !roots.isEmpty else { throw ArrivalFailure.unavailable }
      var keys: [String: Int32] = [:]
      for root in roots {
        guard root.isFileURL, root.path.hasPrefix("/"), root.path != "/", !root.path.contains("\0") else { throw ArrivalReceiveFailure.unsafePath }
        // Canonical parents make aliases share exclusion, including destinations not yet created.
        let path = root.standardizedFileURL.resolvingSymlinksInPath().path
        var ancestors = [path], parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        while true {
          ancestors.append(parent.path)
          if parent.path == "/" { break }
          parent.deleteLastPathComponent()
        }
        if arrival {
          for ancestor in ancestors { keys["writers:" + ancestor] = LOCK_EX }
          keys["arrivals:" + path] = LOCK_EX
        } else {
          keys["writers:" + path] = max(keys["writers:" + path] ?? LOCK_SH, LOCK_SH)
          for ancestor in ancestors { keys["arrivals:" + ancestor] = LOCK_SH }
        }
      }
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let folder = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard folder >= 0 else { throw ArrivalReceiveFailure.diskIO }
      defer { Darwin.close(folder) }
      var info = stat()
      guard fstat(folder, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw ArrivalReceiveFailure.unsafePath }
      let ordered = keys.keys.sorted()
      var opened: [Int32] = []
      do {
        for key in ordered {
          let fd = try Self.openLockFile(folder, CloudSyncBytes.hash(Data(key.utf8)))
          opened.append(fd)
          var file = stat()
          guard fstat(fd, &file) == 0, file.st_mode & S_IFMT == S_IFREG, file.st_uid == getuid(), file.st_nlink == 1,
            file.st_mode & 0o077 == 0 else { throw ArrivalReceiveFailure.unsafePath }
          guard let mode = keys[key], flock(fd, mode | LOCK_NB) == 0 else { throw ArrivalReceiveFailure.ownerBusy }
        }
        return Reservation(descriptors: opened, keys: ordered)
      } catch {
        for fd in opened.reversed() { _ = flock(fd, LOCK_UN); Darwin.close(fd) }
        throw error
      }
    }
    /// 15 Dec 2026: when several writers make the SAME new lock file at the same moment, macOS answers some of them "no
    /// such file", although the file is there an instant later (measured: 2,750 of 3,000 rounds with 16 threads; the second
    /// try always worked, and on the same file). That answer was thrown as a disk fault, so a write, a whole look or an
    /// arriving pack failed. The temporary folder is emptied when the Mac restarts, so every name is new then, just when
    /// all owners start. Tried again, a bounded number of times; a folder that is really gone stays a disk fault.
    private static func openLockFile(_ folder: Int32, _ name: String) throws -> Int32 {
      for _ in 0..<20 {
        let fd = openat(folder, name, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 { return fd }
        let code = errno
        guard code == ENOENT || code == EINTR else { break }
      }
      throw ArrivalReceiveFailure.diskIO
    }
    public func withWriter<T>(at destination: URL, operation: () throws -> T) throws -> T {
      let reservation = try reserve([destination], arrival: false)
      return try withExtendedLifetime(reservation, operation)
    }
  }

  private let registrationsLock = NSLock()
  private var registrations: [String: Binding] = [:]
  private var reservations: [UUID: ArrivalOwnerReservation] = [:]
  private var stopped = false
  private var retiredLifetimes: [CloudArrivalWriteLifetime] = []
  @TaskLocal private static var heldReservation: ArrivalOwnerReservation?
  private final class CaptureScope: @unchecked Sendable {
    let binding: Binding
    private let lock = NSRecursiveLock()
    private var active = true
    init(_ binding: Binding) { self.binding = binding }
    func withHeld<T>(_ operation: () throws -> T) throws -> T {
      try lock.withLock {
        guard active else { throw CancellationError() }
        return try operation()
      }
    }
    func finish() { lock.withLock { active = false } }
  }
  @TaskLocal private static var captureBindings: [CaptureScope] = []
  private let locks: Locks
  private let source: @Sendable (String) throws -> Binding
  private let destination: @Sendable (ArrivalEntry, URL) throws -> Binding
  private let repository: @Sendable (BackendArrivalCode.Key, [PortablePath]) async throws -> Binding
  public init(locks: Locks = .init(), source: @escaping @Sendable (String) throws -> Binding,
    destination: @escaping @Sendable (ArrivalEntry, URL) throws -> Binding,
    repository: @escaping @Sendable (BackendArrivalCode.Key, [PortablePath]) async throws -> Binding) {
    self.locks = locks; self.source = source; self.destination = destination; self.repository = repository
  }
  private func isRetired(_ binding: Binding) -> Bool {
    let fences = binding.additionalLifetimes + [binding.account, binding.attachment].compactMap { $0 }
    return fences.contains { fence in retiredLifetimes.contains { $0 === fence } }
  }

  private func sourceBinding(_ sourceId: String) throws -> Binding {
    let binding = try registrationsLock.withLock {
      guard !stopped else { throw ArrivalFailure.unavailable }
      return registrations[sourceId]
    }
    if let binding { return binding }
    return try source(sourceId)
  }

  private static func contains(_ roots: [URL], _ destination: URL) -> Bool {
    guard destination.isFileURL, !destination.path.contains("\0") else { return false }
    let path = destination.standardizedFileURL.path
    return roots.contains { root in
      let parent = root.standardizedFileURL.path
      return path == parent || path.hasPrefix(parent + "/")
    }
  }

  private func placementBinding(_ entry: ArrivalEntry, _ url: URL) throws -> Binding {
    let registered = try registrationsLock.withLock {
      guard !stopped else { throw ArrivalFailure.unavailable }
      return Array(registrations.values)
    }
    var matches: [Binding] = []
    for binding in registered where Self.contains(binding.roots, url) {
      guard let resolve = binding.resolveDestination else { continue }
      guard binding.validateEntry != nil else { throw ArrivalFailure.unavailable }
      // Only the registered identity owner may admit an entry. A containing path is just a
      // bounds check, never an identity or permission to use a different kind's writer.
      do {
        if try resolve(entry).standardizedFileURL == url.standardizedFileURL { matches.append(binding) }
      } catch ArrivalReceiveFailure.unsupportedPlacement { continue }
    }
    guard matches.count <= 1 else { throw ArrivalFailure.identityMismatch }
    if let binding = matches.first { return binding }
    return try destination(entry, url)
  }

  public func registerArrivalOwner(sourceId: String, binding: Binding) throws {
    guard !sourceId.isEmpty, !sourceId.contains("\0"), !binding.roots.isEmpty,
      let account = binding.account, let attachment = binding.attachment,
      binding.roots.allSatisfy({ $0.isFileURL && $0.path.hasPrefix("/") && $0.path != "/" && !$0.path.contains("\0") }),
      binding.projectIds.isEmpty || (binding.registry != nil && binding.expectedRootRevision != nil) else {
      throw ArrivalFailure.unavailable
    }
    try account.check()
    try attachment.check()
    let previous = registrationsLock.withLock { registrations[sourceId] }
    let oldLive = previous.map {
      $0.account?.isActive == true && $0.attachment?.isActive == true && $0.additionalLifetimes.allSatisfy(\.isActive)
    } ?? false
    if let previous, oldLive, !Self.sameOwner(previous, binding) { throw ArrivalFailure.identityMismatch }
    // W1's cut is also a real source registration. A transitive caller cannot shadow it.
    do {
      let retained = try source(sourceId)
      guard Self.sameOwner(retained, binding) else { throw ArrivalFailure.identityMismatch }
    } catch ArrivalFailure.unavailable {
      // This source is not part of the retained W1 cut; the actual caller is registering it.
    }
    try registrationsLock.withLock {
      guard !stopped, !isRetired(binding) else { throw ArrivalFailure.unavailable }
      if let current = registrations[sourceId] {
        guard let previous, Self.sameOwner(previous, current) else { throw ArrivalReceiveFailure.ownerBusy }
        if oldLive { return }
      }
      registrations[sourceId] = binding
    }
  }

  private static func sameOwner(_ lhs: Binding, _ rhs: Binding) -> Bool {
    lhs.ownerId == rhs.ownerId && lhs.exclusion === rhs.exclusion && lhs.account === rhs.account
      && lhs.attachment === rhs.attachment && lhs.registry === rhs.registry
      && lhs.projectIds == rhs.projectIds && lhs.expectedRootRevision == rhs.expectedRootRevision
      && Set(lhs.roots.map { $0.standardizedFileURL.path }) == Set(rhs.roots.map { $0.standardizedFileURL.path })
      && Set(lhs.additionalExclusions.map(\.id)) == Set(rhs.additionalExclusions.map(\.id))
      && lhs.additionalLifetimes.count == rhs.additionalLifetimes.count
      && zip(lhs.additionalLifetimes, rhs.additionalLifetimes).allSatisfy { $0 === $1 }
  }

  private func preflight(_ binding: Binding, lifetime: CloudArrivalWriteLifetime) throws {
    guard binding.account == nil || binding.account === lifetime else { throw ArrivalFailure.identityMismatch }
    try lifetime.check()
    try binding.attachment?.check()
    for fence in binding.additionalLifetimes { try fence.check() }
    try binding.preflight()
  }

  private func check(_ binding: Binding, entry: ArrivalEntry?, lifetime: CloudArrivalWriteLifetime) throws {
    guard binding.account == nil || binding.account === lifetime else { throw ArrivalFailure.identityMismatch }
    try lifetime.check()
    try binding.attachment?.check()
    for fence in binding.additionalLifetimes { try fence.check() }
    try binding.check()
    if let entry {
      try entry.validate()
      if let project = entry.projectId {
        guard binding.registry != nil, binding.projectIds.contains(project), binding.expectedRootRevision != nil else {
          throw ArrivalFailure.unavailable
        }
      }
      guard let resolve = binding.resolveDestination, binding.validateEntry != nil else { throw ArrivalFailure.unavailable }
      guard Self.contains(binding.roots, try resolve(entry)) else { throw ArrivalReceiveFailure.unsafePath }
    }
    try binding.validateEntry?(entry)
  }

  private static func withBindingMutation<T>(_ binding: Binding, lifetime: CloudArrivalWriteLifetime,
    operation: () throws -> T) throws -> T {
    func acquire(_ index: Int) throws -> T {
      if index == binding.additionalLifetimes.count { return try operation() }
      return try withMutation(account: binding.additionalLifetimes[index]) { try acquire(index + 1) }
    }
    if let secret = BackendArrivalW3Keys.mutationAuthority, secret.account !== lifetime { throw ArrivalFailure.identityMismatch }
    return try withMutation(account: lifetime, attachment: binding.attachment) {
      try BackendArrivalW3Keys.withCurrentOwnerMutationInsideAccount { try acquire(0) }
    }
  }

  /// The registry owns the durable root transaction. This handle holds only its capability,
  /// the real writer's exclusion tokens and OS descriptors across asynchronous staging.
  public final class ArrivalOwnerReservation: @unchecked Sendable {
    fileprivate let id = UUID()
    private let lock = NSRecursiveLock()
    fileprivate let binding: Binding
    fileprivate let lifetime: CloudArrivalWriteLifetime
    private let expectedEntries: [ArrivalEntry]
    private let validate: @Sendable () throws -> Void
    private let onRelease: @Sendable (UUID) -> Void
    private var active = true
    private var os: Reservation?
    private var gates: [(Exclusion, UUID)]
    private var rootTask: Task<BackendPROJRegistry.ArrivalRootReservation, Error>?
    private var roots: BackendPROJRegistry.ArrivalRootReservation?
    private var repositoryWork: RepositoryDrain?
    private var releasing: Task<Void, Never>?

    fileprivate init(binding: Binding, entry: ArrivalEntry?, lifetime: CloudArrivalWriteLifetime, expectedEntries: [ArrivalEntry]? = nil,
      os: Reservation, gates: [(Exclusion, UUID)], validate: @escaping @Sendable () throws -> Void,
      onRelease: @escaping @Sendable (UUID) -> Void) {
      self.binding = binding
      self.expectedEntries = expectedEntries ?? entry.map { [$0] } ?? []
      self.onRelease = onRelease
      self.lifetime = lifetime
      self.os = os
      self.gates = gates
      self.validate = validate
    }

    fileprivate func startRoots() throws {
      guard let registry = binding.registry else {
        guard binding.projectIds.isEmpty else { throw ArrivalFailure.unavailable }
        return
      }
      guard let revision = binding.expectedRootRevision else { throw ArrivalFailure.unavailable }
      try lock.withLock {
        guard active, rootTask == nil else { throw CancellationError() }
        rootTask = Task { [binding, lifetime] in
          try await registry.arrivalReserveRoots(projectIds: binding.projectIds, expectedRevision: revision, lifetime: lifetime)
        }
      }
    }

    fileprivate func acquireRoots() async throws {
      let task = try lock.withLock {
        guard active else { throw CancellationError() }
        return rootTask
      }
      guard let task else {
        guard binding.registry == nil else { throw ArrivalFailure.unavailable }
        return
      }
      let reserved = try await task.value
      let admitted = lock.withLock { () -> Bool in
        guard active else { return false }
        roots = reserved
        return true
      }
      if !admitted {
        await reserved.release()
        throw CancellationError()
      }
    }

    private final class RepositoryDrain: @unchecked Sendable {
      private let lock = NSLock()
      private var finished = false
      private var waiters: [CheckedContinuation<Void, Never>] = []
      func wait() async {
        await withCheckedContinuation { continuation in
          let ready = lock.withLock {
            if finished { return true }
            waiters.append(continuation)
            return false
          }
          if ready { continuation.resume() }
        }
      }
      func finish() {
        let pending = lock.withLock {
          finished = true
          let pending = waiters
          waiters.removeAll()
          return pending
        }
        for waiter in pending { waiter.resume() }
      }
    }

    fileprivate func runRepository(_ operation: BackendArrivalW2Code.RestoreWork) async throws -> ArrivalGitRestoreResult {
      let work = try lock.withLock {
        guard active, repositoryWork == nil else { throw CancellationError() }
        let work = RepositoryDrain()
        repositoryWork = work
        return work
      }
      // The retained W2 operation stays on its original task and keeps its native process
      // cancellation. Stop waits for that actual operation, not a detached substitute.
      defer { work.finish() }
      try Task.checkCancellation()
      return try await operation()
    }

    fileprivate func covers(_ other: Binding) -> Bool {
      binding.ownerId == other.ownerId && binding.account === other.account
        && binding.attachment === other.attachment && binding.registry === other.registry
        && binding.expectedRootRevision == other.expectedRootRevision
        && Set(other.projectIds).isSubset(of: Set(binding.projectIds))
        && other.additionalLifetimes.allSatisfy { fence in binding.additionalLifetimes.contains { $0 === fence } }
        && Set(([other.exclusion] + other.additionalExclusions).map(\.id))
          .isSubset(of: Set(([binding.exclusion] + binding.additionalExclusions).map(\.id)))
        && other.roots.allSatisfy { BackendArrivalB1FileAuthority.contains(binding.roots, $0) }
    }

    fileprivate func admits(_ access: OwnerAccess, destinations: [URL]) -> Bool {
      guard let exclusion = access.exclusion, binding.ownerId == access.id,
        binding.account === access.account,
        binding.attachment === access.attachment,
        binding.attachment === access.generation || binding.additionalLifetimes.contains(where: { $0 === access.generation }),
        ([binding.exclusion] + binding.additionalExclusions).contains(where: { $0 === exclusion }) else { return false }
      return destinations.allSatisfy { BackendArrivalB1FileAuthority.contains(binding.roots, $0) }
    }

    fileprivate func requireExpected(_ originals: [ArrivalEntry]) throws {
      if !expectedEntries.isEmpty {
        guard originals.count == expectedEntries.count, expectedEntries.allSatisfy({ originals.contains($0) }) else {
          throw CloudFailure.versionChanged
        }
      }
    }

    public func withCommit<T>(_ operation: () throws -> T) throws -> T {
      try lock.withLock {
        guard active, os != nil, binding.registry == nil || roots != nil else { throw CancellationError() }
        return try BackendArrivalB1FileAuthority.withBindingMutation(binding, lifetime: lifetime) {
          if let roots {
            return try roots.withCommit {
              try self.validate()
              return try BackendArrivalB1FileAuthority.$heldReservation.withValue(self, operation: operation)
            }
          }
          try self.validate()
          return try BackendArrivalB1FileAuthority.$heldReservation.withValue(self, operation: operation)
        }
      }
    }

    fileprivate func cancelPending() {
      lock.withLock {
        active = false
        rootTask?.cancel()
      }
    }

    public func release() async {
      let task = lock.withLock { () -> Task<Void, Never> in
        if let releasing { return releasing }
        active = false
        rootTask?.cancel()
        let work = repositoryWork
        let rootTask = rootTask
        let roots = roots
        let gates = gates
        let os = os
        let complete = onRelease
        let identifier = id
        self.roots = nil
        self.gates.removeAll()
        self.os = nil
        let task = Task {
          // Native repository work must confirm it has drained before its roots become
          // writable again. Cancellation alone is not evidence that a process stopped.
          if let work { await work.wait() }
          if let roots { await roots.release() }
          else if let rootTask {
            do { let acquired = try await rootTask.value; await acquired.release() }
            catch { /* Failed acquisition owns no registry reservation. */ }
          }
          for (gate, token) in gates.reversed() { gate.release(token) }
          os?.release()
          complete(identifier)
        }
        releasing = task
        return task
      }
      await task.value
    }

    deinit {
      // Callers normally await release. A dropped handle still releases exact tokens; it
      // cannot unlock a replacement reservation on the same ordinary writer.
      rootTask?.cancel()
      let work = repositoryWork
      let roots = roots
      let rootTask = rootTask
      let gates = gates
      let os = os
      let complete = onRelease
      let identifier = id
      if releasing == nil {
        Task {
          if let work { await work.wait() }
          if let roots { await roots.release() }
          else if let rootTask {
            do { let acquired = try await rootTask.value; await acquired.release() }
            catch { /* Failed acquisition owns no registry reservation. */ }
          }
          for (gate, token) in gates.reversed() { gate.release(token) }
          os?.release()
          complete(identifier)
        }
      }
    }
  }

  public func reserveArrivalOwner(sourceId: String, entry: ArrivalEntry?,
    lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalOwnerReservation {
    let binding = try sourceBinding(sourceId)
    guard binding.account === lifetime, binding.attachment != nil else { throw ArrivalFailure.identityMismatch }
    try preflight(binding, lifetime: lifetime)
    try entry?.validate()
    if entry != nil, binding.resolveDestination == nil || binding.validateEntry == nil { throw ArrivalFailure.unavailable }
    let os = try locks.reserve(binding.roots, arrival: true)
    var gates: [(Exclusion, UUID)] = []
    do {
      for gate in ([binding.exclusion] + binding.additionalExclusions).sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
        gates.append((gate, try gate.reserve()))
      }
    } catch {
      for (gate, token) in gates.reversed() { gate.release(token) }
      os.release()
      throw error
    }
    let reservation = ArrivalOwnerReservation(binding: binding, entry: entry, lifetime: lifetime, os: os, gates: gates,
      validate: { [weak self] in
        guard let self else { throw ArrivalFailure.unavailable }
        guard Self.sameOwner(try sourceBinding(sourceId), binding) else { throw ArrivalFailure.identityMismatch }
        try check(binding, entry: entry, lifetime: lifetime)
      }, onRelease: { [weak self] id in
        guard let self else { return }
        registrationsLock.withLock { reservations[id] = nil }
      })
    do {
      try registrationsLock.withLock {
        guard !stopped, !isRetired(binding) else { throw CancellationError() }
        reservations[reservation.id] = reservation
      }
      try reservation.startRoots()
      try await withTaskCancellationHandler {
        try await reservation.acquireRoots()
        try reservation.withCommit {}
      } onCancel: { reservation.cancelPending() }
      return reservation
    } catch {
      await reservation.release()
      throw error
    }
  }

  /// Attachment stop calls this and awaits exact release, including an in-flight registry
  /// acquisition. It never releases another account's or a newer attachment's reservations.
  public func releaseArrivalOwners(lifetime: CloudArrivalWriteLifetime) async {
    let owned = registrationsLock.withLock {
      if !retiredLifetimes.contains(where: { $0 === lifetime }) { retiredLifetimes.append(lifetime) }
      return reservations.values.filter { reservation in
        reservation.lifetime === lifetime || reservation.binding.attachment === lifetime
          || reservation.binding.additionalLifetimes.contains { $0 === lifetime }
      }
    }
    for reservation in owned { await reservation.release() }
    registrationsLock.withLock {
      registrations = registrations.filter { _, binding in
        binding.account !== lifetime && binding.attachment !== lifetime
          && !binding.additionalLifetimes.contains { $0 === lifetime }
      }
    }
  }

  public func stopArrivalOwners() async {
    let active = registrationsLock.withLock {
      stopped = true
      return Array(reservations.values)
    }
    for reservation in active { await reservation.release() }
    registrationsLock.withLock {
      registrations.removeAll()
    }
  }

  public func withCapture(sourceId: String, operation: () throws -> Void) throws {
    let binding = try sourceBinding(sourceId)
    if let account = binding.account { try preflight(binding, lifetime: account) }
    else { try binding.preflight() }
    if let witness = Self.captureBindings.last(where: { scope in
      let held = scope.binding
      return held.exclusion === binding.exclusion && held.account === binding.account && held.attachment === binding.attachment
        && binding.ownerId == held.ownerId && binding.registry === held.registry
        && binding.expectedRootRevision == held.expectedRootRevision
        && binding.additionalLifetimes.allSatisfy { fence in held.additionalLifetimes.contains { $0 === fence } }
        && Set(binding.additionalExclusions.map(\.id)).isSubset(of: Set(held.additionalExclusions.map(\.id)))
        && binding.roots.allSatisfy { Self.contains(held.roots, $0) }
    }) {
      try witness.withHeld {
        try binding.check()
        try binding.validateEntry?(nil)
        try operation()
      }
      return
    }
    if let held = Self.heldReservation, held.covers(binding) {
      try held.withCommit {
        try binding.check()
        try binding.validateEntry?(nil)
        try operation()
      }
      return
    }
    let reservation = try locks.reserve(binding.roots, arrival: true)
    try withExtendedLifetime(reservation) {
      try binding.withExclusive {
        func work() throws {
          try binding.check()
          try binding.validateEntry?(nil)
          let witness = CaptureScope(binding)
          try witness.withHeld {
            defer { witness.finish() }
            try Self.$captureBindings.withValue(Self.captureBindings + [witness], operation: operation)
          }
        }
        if let account = binding.account {
          try Self.withBindingMutation(binding, lifetime: account) { try work() }
        } else { try work() }
      }
    }
  }

  public func withPlacement(entry: ArrivalEntry, destination: URL, lifetime: CloudArrivalWriteLifetime,
    operation: () throws -> ArrivalPlacementReceipt) throws -> ArrivalPlacementReceipt {
    try entry.validate()
    let binding = try placementBinding(entry, destination)
    guard Self.contains(binding.roots, destination) else { throw ArrivalReceiveFailure.unsafePath }
    try preflight(binding, lifetime: lifetime)
    func work() throws -> ArrivalPlacementReceipt {
      if let account = binding.account, account !== lifetime { throw ArrivalFailure.identityMismatch }
      if let resolve = binding.resolveDestination {
        try check(binding, entry: entry, lifetime: lifetime)
        guard try resolve(entry).standardizedFileURL == destination.standardizedFileURL else { throw ArrivalReceiveFailure.unsafePath }
      } else {
        try binding.check()
        try binding.validateEntry?(entry)
      }
      try lifetime.check(); try binding.attachment?.check()
      for fence in binding.additionalLifetimes { try fence.check() }
      let receipt = try operation()
      guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
        receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256 else {
        throw ArrivalReceiveFailure.ownerVerification
      }
      return receipt
    }
    if let held = Self.heldReservation, held.covers(binding) {
      return try held.withCommit(work)
    }
    // A synchronous compatibility call cannot manufacture an async registry transaction.
    guard binding.registry == nil else { throw ArrivalFailure.unavailable }
    let reservation = try locks.reserve(binding.roots, arrival: true)
    return try withExtendedLifetime(reservation) {
      try binding.withExclusive { try Self.withBindingMutation(binding, lifetime: lifetime, operation: work) }
    }
  }

  /// G61 is the ordinary shape/materialization owner. The caller supplies the original
  /// issued by G05 and the engine's retained stage; this route never reconstructs history
  /// from today's file or creates a second stage/store.
  public func restoreArrivalOriginal(entry: ArrivalEntry, original: ArrivalPinnedRangeStage.Original,
    destination: URL, stage: ArrivalPinnedRangeStage, lifetime: CloudArrivalWriteLifetime) async throws -> ArrivalPlacementReceipt {
    let binding = try placementBinding(entry, destination)
    guard binding.account === lifetime, binding.attachment != nil,
      Self.contains(binding.roots, destination), entry.removed == nil,
      entry.rawBytes.value == original.rawBytes, entry.rawSha256 == original.rawSha256,
      entry.storageClass == original.storageClass, entry.keyEpoch == original.keyEpoch else { throw ArrivalFailure.identityMismatch }
    try preflight(binding, lifetime: lifetime)
    let receipt = try await BackendArrivalOrdinaryFileRestore.restore(entry: entry, original: original,
      destination: destination, files: self, stage: stage, lifetime: lifetime)
    try preflight(binding, lifetime: lifetime)
    guard receipt.recordId == entry.recordId, receipt.versionId == entry.versionId,
      receipt.rawSha256 == entry.rawSha256, receipt.normalizedSha256 == entry.normalizedSha256 else {
      throw ArrivalReceiveFailure.ownerVerification
    }
    return receipt
  }

  public func withRepository(key: BackendArrivalCode.Key, roots: [PortablePath], authority: BackendArrivalW2Code.Authority,
    operation: BackendArrivalW2Code.RestoreWork) async throws -> ArrivalGitRestoreResult {
    let binding = try await repository(key, roots)
    guard binding.account === authority.account, binding.attachment != nil else { throw ArrivalFailure.identityMismatch }
    guard binding.registry != nil, binding.expectedRootRevision != nil, binding.projectIds.contains(key.projectId) else {
      throw ArrivalFailure.unavailable
    }
    try preflight(binding, lifetime: authority.account)
    let os = try locks.reserve(binding.roots, arrival: true)
    var gates: [(Exclusion, UUID)] = []
    do {
      for gate in ([binding.exclusion] + binding.additionalExclusions).sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
        gates.append((gate, try gate.reserve()))
      }
    } catch {
      for (gate, token) in gates.reversed() { gate.release(token) }
      os.release()
      throw error
    }
    let reserved = ArrivalOwnerReservation(binding: binding, entry: nil, lifetime: authority.account, os: os, gates: gates,
      validate: { try authority.check(); try binding.check(); try binding.validateEntry?(nil) },
      onRelease: { [weak self] id in
        guard let self else { return }
        registrationsLock.withLock { reservations[id] = nil }
      })
    do {
      try registrationsLock.withLock {
        guard !stopped, !isRetired(binding) else { throw CancellationError() }
        reservations[reserved.id] = reserved
      }
      try reserved.startRoots()
      let result = try await withTaskCancellationHandler {
        try await reserved.acquireRoots()
        try reserved.withCommit {}
        // The tracked native work owns cancellation/drain. No synchronous lock witness is
        // installed across its await; its actual final writers keep their own W2 authority.
        let result = try await reserved.runRepository(operation)
        try reserved.withCommit {}
        return result
      } onCancel: { reserved.cancelPending() }
      await reserved.release()
      return result
    } catch {
      await reserved.release()
      throw error
    }
  }

}

/// A live projection retained by the actual files graph; it owns no file metadata or journal.
public final class BackendArrivalB1FileBindings: @unchecked Sendable {
  public struct Cut: Sendable {
    public let id: UUID
    public let sources: [String: BackendArrivalB1FileAuthority.Binding]
    public let destination: @Sendable (ArrivalEntry, URL) throws -> BackendArrivalB1FileAuthority.Binding
    public let repository: @Sendable (BackendArrivalCode.Key, [PortablePath]) throws -> BackendArrivalB1FileAuthority.Binding
    public init(id: UUID, sources: [String: BackendArrivalB1FileAuthority.Binding],
      destination: @escaping @Sendable (ArrivalEntry, URL) throws -> BackendArrivalB1FileAuthority.Binding,
      repository: @escaping @Sendable (BackendArrivalCode.Key, [PortablePath]) throws -> BackendArrivalB1FileAuthority.Binding) {
      self.id = id; self.sources = sources; self.destination = destination; self.repository = repository
    }
  }
  private let lock = NSLock()
  private var cut: Cut?
  public init() {}
  public func install(_ cut: Cut) { lock.withLock { self.cut = cut } }
  public func remove(_ id: UUID) { lock.withLock { if cut?.id == id { cut = nil } } }
  public func requireCurrent(_ id: UUID) throws {
    try lock.withLock { guard cut?.id == id else { throw ArrivalFailure.unavailable } }
  }
  private func current() throws -> Cut { try lock.withLock { guard let cut else { throw ArrivalFailure.unavailable }; return cut } }
  public func source(_ id: String) throws -> BackendArrivalB1FileAuthority.Binding {
    guard let binding = try current().sources[id] else { throw ArrivalFailure.unavailable }
    return binding
  }
  public func destination(_ entry: ArrivalEntry, _ url: URL) throws -> BackendArrivalB1FileAuthority.Binding { try current().destination(entry, url) }
  public func repository(_ key: BackendArrivalCode.Key, _ paths: [PortablePath]) throws -> BackendArrivalB1FileAuthority.Binding { try current().repository(key, paths) }
}

extension BackendArrivalB1FileAuthority {
  /// Uses the owning actor's actual keeper and connection, admitted only under its Exclusion.
  /// These are not another revision store: the head is a pointer into that keeper's originals.
  public final class Custody: @unchecked Sendable {
    private let keeper: BackendCloudVersionKeeper
    private let database: BackendCloudBrainFilesDatabase
    private let marks: CloudDeleteState
    private let kind: String
    private let routeKind: String
    private let device: String
    private let now: @Sendable () -> Int64
    private let locks: Locks
    init(keeper: BackendCloudVersionKeeper, database: BackendCloudBrainFilesDatabase, marks: CloudDeleteState,
      kind: String, device: String, now: @escaping @Sendable () -> Int64, locks: Locks, routeKind: String) throws {
      self.keeper = keeper; self.database = database; self.marks = marks; self.kind = kind; self.device = device; self.now = now; self.locks = locks; self.routeKind = routeKind
      try database.exec("""
        CREATE TABLE IF NOT EXISTS arrival_file_catalog_receipts(scope TEXT NOT NULL,generation TEXT NOT NULL,body BLOB NOT NULL,PRIMARY KEY(scope,generation));
        CREATE TABLE IF NOT EXISTS arrival_file_heads(record_id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, path TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS arrival_file_entries(record_id TEXT NOT NULL, version_id TEXT NOT NULL, body BLOB NOT NULL,
          PRIMARY KEY(record_id,version_id));
        CREATE TABLE IF NOT EXISTS arrival_file_published_entries(record_id TEXT NOT NULL, version_id TEXT NOT NULL, body BLOB NOT NULL,
          PRIMARY KEY(record_id,version_id));
        CREATE TABLE IF NOT EXISTS arrival_file_ancestry(version_id TEXT PRIMARY KEY, parents BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS arrival_file_pending(group_id TEXT PRIMARY KEY, body BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS arrival_file_purged(record_id TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS arrival_file_accepted(group_id TEXT PRIMARY KEY, pending BLOB NOT NULL, receipt BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS arrival_file_publication_ack(group_id TEXT PRIMARY KEY, acknowledged INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS arrival_file_removed(record_id TEXT PRIMARY KEY, original BLOB NOT NULL, removed BLOB NOT NULL,
          intent BLOB NOT NULL, group_id TEXT NOT NULL, accepted INTEGER, generation TEXT);
        CREATE TABLE IF NOT EXISTS arrival_file_delete_receipts(record_id TEXT NOT NULL,version_id TEXT NOT NULL,body BLOB NOT NULL,
          PRIMARY KEY(record_id,version_id));
        """)
    }
    public func disposition(place: String, destination: URL? = nil, registeredRoot: URL? = nil) throws -> ArrivalLocalDisposition {
      if let mark = try marks.mark(at: place)?.mark {
        return mark == .notOnThisMac ? .notOnThisDevice : .onlyOnThisDevice
      }
      if let destination, let registeredRoot {
        try BackendArrivalProjects.Disk.local.verifyRoot(registeredRoot)
        var info = stat()
        if lstat(destination.path, &info) != 0 {
          guard errno == ENOENT else { throw ArrivalFailure.unavailable }
          if try database.first("SELECT 1 FROM arrival_file_heads WHERE path=? LIMIT 1", [.text(place)]) != nil {
            try marks.putMark(.init(place: place, mark: .notOnThisMac, at: now()))
            return .notOnThisDevice
          }
        }
      }
      return .required
    }
    public func version(record: String, fingerprint: String, stamp: Int64, place: String) throws -> BackendArrivalProjects.Version {
      if let current = try head(record),
        CloudSyncBytes.hash(try CloudWire.canonical(current.payload) + Data((current.normalizedSha256 ?? current.rawSha256).utf8)) == fingerprint {
        let published = try database.first("SELECT body FROM arrival_file_published_entries WHERE record_id=? AND version_id=?",
          [.text(current.recordId), .text(current.versionId)])?.data(0)
        return .init(id: current.versionId, parents: current.parents, deviceId: current.originDeviceId,
          modifiedAt: current.modifiedAt, published: try published.map { try JSONDecoder().decode(ArrivalEntry.self, from: $0) })
      }
      if let original = try keeper.arrivalOriginalVersion(itemKey: record, sha256: fingerprint) {
        if try database.first("SELECT 1 FROM arrival_file_heads WHERE record_id=?", [.text(record)]) == nil {
          try database.run("INSERT INTO arrival_file_heads(record_id,fingerprint,path) VALUES (?,?,?)", [.text(record), .text(fingerprint), .text(place)])
        }
        return original
      }
      let head = try database.first("SELECT fingerprint FROM arrival_file_heads WHERE record_id=?", [.text(record)])?.string(0)
      let previous = try head.flatMap { try keeper.arrivalOriginalVersion(itemKey: record, sha256: $0) }
      let version = BackendArrivalProjects.Version(id: UUID().uuidString.lowercased(), parents: previous.map { [$0.id] } ?? [], deviceId: device, modifiedAt: stamp)
      try keeper.arrivalRememberOriginal(version, itemKey: record, sha256: fingerprint)
      try database.run("INSERT OR IGNORE INTO arrival_file_ancestry(version_id,parents) VALUES (?,?)", [.text(version.id), .blob(try CloudWire.canonical(version.parents))])
      try database.run("INSERT OR REPLACE INTO arrival_file_heads(record_id,fingerprint,path) VALUES (?,?,?)", [.text(record), .text(fingerprint), .text(place)])
      return version
    }
    public func requireArrivalOriginal(_ entry: ArrivalEntry) throws {
      try entry.validate()
      guard let body = try database.first("SELECT body FROM arrival_file_entries WHERE record_id=? AND version_id=?",
        [.text(entry.recordId), .text(entry.versionId)])?.data(0) else { return }
      let known = try JSONDecoder().decode(ArrivalEntry.self, from: body)
      guard try entryShape(known) == entryShape(entry) else { throw CloudFailure.idReused }
      if let accepted = try database.first("SELECT body FROM arrival_file_published_entries WHERE record_id=? AND version_id=?",
        [.text(entry.recordId), .text(entry.versionId)])?.data(0) {
        guard accepted == (try CloudWire.canonical(entry)) else { throw CloudFailure.idReused }
      }
    }

    public func remember(_ entry: ArrivalEntry, fingerprint: String, published: Bool) throws {
      guard entry.storageClass == .brain, entry.removed == nil else { throw ArrivalFailure.unavailable }
      try entry.validate()
      let body = try CloudWire.canonical(entry)
      if let old = try database.first("SELECT body FROM arrival_file_entries WHERE record_id=? AND version_id=?",
        [.text(entry.recordId), .text(entry.versionId)])?.data(0) {
        let prior = try JSONDecoder().decode(ArrivalEntry.self, from: old)
        guard try entryShape(prior) == entryShape(entry) else { throw CloudFailure.idReused }
      } else {
        try database.run("INSERT INTO arrival_file_entries(record_id,version_id,body) VALUES (?,?,?)",
          [.text(entry.recordId), .text(entry.versionId), .blob(body)])
      }
      try database.run("INSERT OR IGNORE INTO arrival_file_ancestry(version_id,parents) VALUES (?,?)", [.text(entry.versionId), .blob(try CloudWire.canonical(entry.parents))])
      guard published else { return }
      if let accepted = try database.first("SELECT body FROM arrival_file_published_entries WHERE record_id=? AND version_id=?",
        [.text(entry.recordId), .text(entry.versionId)])?.data(0) {
        guard accepted == body else { throw CloudFailure.idReused }
      } else {
        try database.run("INSERT INTO arrival_file_published_entries(record_id,version_id,body) VALUES (?,?,?)",
          [.text(entry.recordId), .text(entry.versionId), .blob(body)])
      }
      let original = BackendArrivalProjects.Version(id: entry.versionId, parents: entry.parents, deviceId: entry.originDeviceId, modifiedAt: entry.modifiedAt, published: entry)
      try keeper.arrivalRememberOriginal(original, itemKey: entry.recordId, sha256: originalKey(entry, fingerprint: fingerprint))
    }
    private func originalKey(_ entry: ArrivalEntry, fingerprint: String) -> String {
      CloudSyncBytes.hash(Data((entry.versionId + "\n" + fingerprint).utf8))
    }
    private func entryShape(_ entry: ArrivalEntry) throws -> Data {
      let body = try CloudWire.canonical(entry)
      let parsed = try CloudWire.decode(CloudValue.self, from: body, maximumBytes: body.count)
      return try CloudWire.canonical(CloudValue(parsed.raw.setting("slices", .array([]))))
    }
    private func publishedEntry(_ entry: ArrivalEntry) throws -> ArrivalEntry {
      guard let body = try database.first("SELECT body FROM arrival_file_published_entries WHERE record_id=? AND version_id=?",
        [.text(entry.recordId), .text(entry.versionId)])?.data(0) else { return entry }
      return try JSONDecoder().decode(ArrivalEntry.self, from: body)
    }
    public func adopt(_ entry: ArrivalEntry, fingerprint: String, place: String) throws {
      try remember(entry, fingerprint: fingerprint, published: true)
      try database.run("INSERT OR REPLACE INTO arrival_file_heads(record_id,fingerprint,path) VALUES (?,?,?)", [.text(entry.recordId), .text(originalKey(entry, fingerprint: fingerprint)), .text(place)])
    }
    /// Stream old ordinary bytes into the actual keeper's content namespace, then index and
    /// independently hash that copy. No Data fallback or legacy per-file/day cap is involved.
    public func retain(entry: ArrivalEntry, destination: URL, choosingVersion: Bool = false) throws {
      guard entry.storageClass == .brain else { throw ArrivalFailure.unavailable }
      var info = stat()
      if lstat(destination.path, &info) != 0 {
        if errno == ENOENT { return }
        throw ArrivalReceiveFailure.diskIO
      }
      if info.st_mode & S_IFMT == S_IFDIR || info.st_mode & S_IFMT == S_IFLNK {
        let data: Data
        if info.st_mode & S_IFMT == S_IFLNK {
          data = Data(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path).utf8)
        } else {
          data = try CloudWire.canonical(CloudValue(.object([
            .init("mode", .number(Double(info.st_mode & 0o777))),
            .init("mtime", .number(Double(info.st_mtimespec.tv_sec) * 1000 + Double(info.st_mtimespec.tv_nsec) / 1_000_000))
          ])))
        }
        try keeper.keep(kind: kind, itemKey: entry.recordId, name: destination.lastPathComponent, place: destination.path,
          at: Int64(info.st_mtimespec.tv_sec) * 1000 + Int64(info.st_mtimespec.tv_nsec) / 1_000_000,
          device: device, content: data, now: now())
        return
      }
      guard info.st_mode & S_IFMT == S_IFREG else { throw ArrivalReceiveFailure.ownerBusy }
      let disk = BackendArrivalProjects.Disk.local
      let before = try disk.node(destination), hash = try disk.hash(destination)
      let target = keeper.contentURL(kind: kind, sha256: hash)
      try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let temporary = target.deletingLastPathComponent().appendingPathComponent(".arrival-keep-" + UUID().uuidString)
      defer { _ = Darwin.unlink(temporary.path) }
      let source = try BackendArrivalProjects.openRegular(destination)
      defer { Darwin.close(source) }
      let output = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard output >= 0 else { throw ArrivalReceiveFailure.diskIO }
      defer { Darwin.close(output) }
      var buffer = [UInt8](repeating: 0, count: CloudArrivalBundle.readBufferBytes)
      while true {
        try Task.checkCancellation()
        let count = buffer.withUnsafeMutableBytes { Darwin.read(source, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR { continue }
        guard count >= 0 else { throw ArrivalReceiveFailure.diskIO }
        if count == 0 { break }
        var offset = 0
        while offset < count {
          let written = buffer.withUnsafeBytes { Darwin.write(output, $0.baseAddress?.advanced(by: offset), count - offset) }
          if written < 0, errno == EINTR { continue }
          guard written > 0 else { throw ArrivalReceiveFailure.diskIO }
          offset += written
        }
      }
      guard fsync(output) == 0, try disk.node(destination) == before, try disk.hash(temporary) == hash else { throw ArrivalReceiveFailure.ownerVerification }
      guard Darwin.rename(temporary.path, target.path) == 0 else { throw ArrivalReceiveFailure.diskIO }
      try BackendCloudBrainMemoryHash.synchronize(target)
      guard try disk.hash(target) == hash else { throw ArrivalReceiveFailure.ownerVerification }
      let prior = try database.first("SELECT fingerprint FROM arrival_file_heads WHERE record_id=?", [.text(entry.recordId)])?.string(0)
      let original = try prior.flatMap { try keeper.arrivalOriginalVersion(itemKey: entry.recordId, sha256: $0) }
      // A known descendant/local newer concurrent head is never overwritten by an older arrival.
      if !choosingVersion, original?.id != entry.versionId {
        let incomingDescends = try original.map { try ancestor($0.id, of: entry.versionId, direct: entry.parents) } ?? false
        if !incomingDescends {
          let localDescends = try original.map { try ancestor(entry.versionId, of: $0.id, direct: $0.parents) } ?? false
          let newest = CloudBootFilesRules.newest(local: .init(at: original?.modifiedAt ?? before.modifiedAt, device: original?.deviceId ?? device, firstCopy: original == nil || original?.parents.isEmpty == true),
            arrived: .init(at: entry.modifiedAt, device: entry.originDeviceId, firstCopy: entry.parents.isEmpty), now: now())
          if localDescends || newest == .local { throw ArrivalReceiveFailure.ownerBusy }
        }
      }
      if let original { try keeper.arrivalRememberOriginal(original, itemKey: entry.recordId, sha256: hash) }
      try keeper.database().run("""
        INSERT INTO versions(item_key,kind,name,place,at,device,bytes,sha256,kept_until) VALUES (?,?,?,?,?,?,?,?,?)
        ON CONFLICT(item_key,sha256) DO UPDATE SET kept_until=MAX(kept_until,excluded.kept_until)
        """, [.text(entry.recordId), .text(kind), .text(destination.lastPathComponent), .text(destination.path),
        .int(original?.modifiedAt ?? before.modifiedAt), .text(original?.deviceId ?? device), .int(before.bytes), .text(hash), .int(now() + CloudBootFilesRules.keptFor)])
    }
    private func ancestor(_ target: String, of version: String, direct: [String]) throws -> Bool {
      if target == version { return true }
      var pending = direct, visited = Set<String>(), unknown = false
      while let next = pending.popLast() {
        if next == target { return true }
        guard visited.insert(next).inserted else { continue }
        if let bytes = try database.first("SELECT parents FROM arrival_file_ancestry WHERE version_id=?", [.text(next)])?.data(0) {
          pending += try JSONDecoder().decode([String].self, from: bytes)
        } else { unknown = true }
      }
      guard !unknown else { throw ArrivalReceiveFailure.ownerBusy }
      return false
    }
    public func currentEntries() throws -> [ArrivalEntry] {
      try database.rows("SELECT body FROM arrival_file_entries WHERE record_id NOT IN (SELECT record_id FROM arrival_file_removed)")
        .compactMap { row in
          guard let data = row.data(0) else { throw ArrivalFailure.invalidWire }
          let entry = try JSONDecoder().decode(ArrivalEntry.self, from: data)
          guard let head = try database.first("SELECT fingerprint FROM arrival_file_heads WHERE record_id=?", [.text(entry.recordId)])?.string(0),
            let version = try keeper.arrivalOriginalVersion(itemKey: entry.recordId, sha256: head), version.id == entry.versionId else { return nil }
          return try version.published ?? publishedEntry(entry)
        }
    }
    public func rememberCatalog(_ index: ArrivalVerifiedIndex, subject: String) throws {
      guard index.isForAccount(subject), index.scanComplete, let publication = index.publication,
        publication.generation == index.generation, publication.inventory == index.inventory,
        publication.members == index.members else { throw ArrivalReceiveFailure.invalidIndex }
      let scope = index.projectId ?? "", generation = String(index.generation.value), body = try CloudWire.canonical(publication)
      if let saved = try database.first("SELECT body FROM arrival_file_catalog_receipts WHERE scope=? AND generation=?", [.text(scope), .text(generation)])?.data(0) {
        let original = try JSONDecoder().decode(ArrivalIndexAnswer.self, from: saved)
        guard original.descriptorHash == publication.descriptorHash, original.committedAt == publication.committedAt,
          original.inventory == publication.inventory, original.members == publication.members else { throw CloudFailure.idReused }
        return
      }
      try database.run("INSERT INTO arrival_file_catalog_receipts(scope,generation,body) VALUES (?,?,?)", [.text(scope), .text(generation), .blob(body)])
    }
    public func manualRows(names: [String: String] = [:], projects: [String: String] = [:]) throws -> [BackendCloudContents.Item] {
      let removed = try allRemoved().filter { try keeper.bin(itemKey: $0.0.recordId) != nil }
      let removedByRecord = Dictionary(removed.map { ($0.0.recordId, $0.2) }, uniquingKeysWith: { first, _ in first })
      return try (currentEntries() + removed.map { $0.0 }).map { entry in
        let path = entry.path?.segments ?? []
        let name = path.last ?? entry.kind
        guard let place = try database.first("SELECT path FROM arrival_file_heads WHERE record_id=?", [.text(entry.recordId)])?.string(0) else { throw ArrivalFailure.unavailable }
        let local = try disposition(place: place)
        let shownKind: BackendCloudContents.Kind
        switch entry.kind {
        case "rules": shownKind = .instructionFiles
        case "cloud-folder": shownKind = .cloudFolder
        case "artifacts": shownKind = .artifacts
        default: shownKind = .projects
        }
        var row = BackendCloudContents.Item(id: entry.recordId, kind: shownKind, name: name,
          place: entry.projectId.flatMap { projects[$0] }, changedBy: names[entry.originDeviceId] ?? "", changedAt: entry.modifiedAt, presence: [], onDevices: [], history: [],
          bytes: entry.rawBytes.value, entries: nil, note: nil, isText: false)
        row.canOpen = entry.payload.raw["type"].string == "file"
        if let item = try item(entry, kind: routeKind) { row.deleteItems = [item]; row.canRemove = removedByRecord[entry.recordId] == nil }
        if let removal = removedByRecord[entry.recordId] { row.state = .inBin(removedAt: removal.at); row.canRemove = false; row.canPutBack = false }
        row.localMark = local == .required ? nil : (local == .notOnThisDevice ? .notOnThisMac : .onlyOnThisMac)
        row.folder = Array(path.dropLast())
        row.versions = try keeper.versions(itemKey: entry.recordId).map { kept in
          let original = try keeper.arrivalOriginalVersion(itemKey: entry.recordId, sha256: kept.sha256)
          let usable = try original.map { try database.first("SELECT 1 FROM arrival_file_entries WHERE record_id=? AND version_id=?", [.text(entry.recordId), .text($0.id)]) != nil } ?? false
          return .init(id: original?.id ?? kept.sha256, at: kept.at, device: names[kept.device] ?? "", bytes: kept.bytes, keptUntil: kept.keptUntil, canUse: usable)
        }
        return row
      }
    }
    public func manualEntry(_ record: String) throws -> ArrivalEntry? { try head(record) }
    public func manualOpen(record: String, version: String?, destination: URL) throws -> Data? {
      guard let entry = try head(record) else { throw ArrivalFailure.unavailable }
      if let version {
        for kept in try keeper.versions(itemKey: record) {
          let original = try keeper.arrivalOriginalVersion(itemKey: record, sha256: kept.sha256)
          if kept.sha256 == version || original?.id == version { return keeper.content(kind: kind, sha256: kept.sha256) }
        }
        throw ArrivalFailure.unavailable
      }
      if let bin = try keeper.bin(itemKey: record) { return keeper.content(kind: kind, sha256: bin.sha256) }
      guard try verify(entry, destination: destination) else { throw ArrivalReceiveFailure.ownerVerification }
      return try Data(contentsOf: destination)
    }
    public func item(_ entry: ArrivalEntry, kind: String) throws -> CloudDeleteItem? {
      guard let head = try head(entry.recordId) else { return nil }
      let place = try database.first("SELECT path FROM arrival_file_heads WHERE record_id=?", [.text(entry.recordId)])?.string(0)
      return .init(id: entry.recordId, kind: kind, name: head.path?.segments.last ?? head.kind, place: place)
    }
    public func mark(_ entry: ArrivalEntry) throws -> CloudDeleteMark? {
      guard let place = try database.first("SELECT path FROM arrival_file_heads WHERE record_id=?", [.text(entry.recordId)])?.string(0) else { return nil }
      return try marks.mark(at: place)
    }
    private func head(_ record: String) throws -> ArrivalEntry? {
      guard let fingerprint = try database.first("SELECT fingerprint FROM arrival_file_heads WHERE record_id=?", [.text(record)])?.string(0),
        let original = try keeper.arrivalOriginalVersion(itemKey: record, sha256: fingerprint),
        let bytes = try database.first("SELECT body FROM arrival_file_entries WHERE record_id=? AND version_id=?", [.text(record), .text(original.id)])?.data(0) else { return nil }
      return try original.published ?? publishedEntry(JSONDecoder().decode(ArrivalEntry.self, from: bytes))
    }
    private func allRemoved() throws -> [(ArrivalEntry, ArrivalEntry, CloudDeleteIntent, Int64?)] {
      try database.rows("SELECT original,removed,intent,accepted FROM arrival_file_removed WHERE record_id NOT IN (SELECT record_id FROM arrival_file_purged)").map { row in
        guard let original = row.data(0), let removed = row.data(1), let intent = row.data(2) else { throw ArrivalFailure.invalidWire }
        return (try JSONDecoder().decode(ArrivalEntry.self, from: original), try JSONDecoder().decode(ArrivalEntry.self, from: removed),
          try JSONDecoder().decode(CloudDeleteIntent.self, from: intent), row.isNull(3) ? nil : row.int(3))
      }
    }
    private func receipt(_ entry: ArrivalEntry) -> ArrivalPlacementReceipt {
      .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256, normalizedSha256: entry.normalizedSha256)
    }
    public func perform(_ action: BackendArrivalW8Delete.OwnerAction, lease: BackendArrivalW8Delete.Lease,
      access: OwnerAccess, reservation supplied: ArrivalOwnerReservation? = nil) throws -> BackendArrivalW8Delete.OwnerAnswer {
      if let supplied {
        guard supplied.admits(access, destinations: []) else { throw ArrivalFailure.unavailable }
        return try BackendArrivalB1FileAuthority.withKeeperMutation(lease: lease, access: access) {
          try supplied.withCommit { try performOwned(action, lease: lease, access: access, reservation: supplied) }
        }
      }
      return try BackendArrivalB1FileAuthority.withKeeperMutation(lease: lease, access: access) {
        try performOwned(action, lease: lease, access: access, reservation: nil)
      }
    }

    private func performOwned(_ action: BackendArrivalW8Delete.OwnerAction, lease: BackendArrivalW8Delete.Lease,
      access: OwnerAccess, reservation supplied: ArrivalOwnerReservation?) throws -> BackendArrivalW8Delete.OwnerAnswer {
      let selected: [ArrivalEntry]
      switch action {
      case .delete(_, let entries, _, _), .restore(let entries, _, _): selected = entries
      case .remove(let entry, _), .removeVerified(let entry, _, _, _): selected = [entry]
      case .useVersion(let record, _): selected = try head(record).map { [$0] } ?? []
      case .bringBack(let items, _), .purge(let items):
        selected = try items.map { item in
          guard let original = try head(item.id) else { throw BackendArrivalW8Delete.Failure.changed }
          return original
        }
      case .catalog, .recordPublication, .published, .notHere, .binGroups, .pending, .putBack:
        selected = []
      }
      for entry in selected { guard access.kinds.contains(entry.kind), entry.storageClass == .brain else { throw ArrivalFailure.unavailable } }
      let originals = try selected.map { entry in
        if entry.removed != nil {
          guard let original = try head(entry.recordId) else { throw BackendArrivalW8Delete.Failure.changed }
          return original
        }
        return entry
      }
      try supplied?.requireExpected(originals)
      let destinations = try originals.map { try access.target($0) }
      let roots = destinations.map { $0.segments.reduce($0.root) { $0.appendingPathComponent($1) } }
      let borrowed = supplied
      let usesBorrowed = borrowed?.admits(access, destinations: roots) == true
      guard roots.isEmpty || !access.requiresRootReservation || usesBorrowed else { throw ArrivalFailure.unavailable }
      let reservation = roots.isEmpty || usesBorrowed ? nil : try locks.reserve(roots, arrival: true)
      func mutate() throws -> BackendArrivalW8Delete.OwnerAnswer {
          try access.check()
          try lease.require(selected)
          for entry in selected { guard try access.choice(entry) else { throw ArrivalReceiveFailure.ownerBusy } }
          switch action {
          case .delete(let items, let entries, let scope, let actor):
            guard items.count == entries.count, !entries.isEmpty else { throw BackendArrivalW8Delete.Failure.changed }
            for entry in entries {
              guard let current = try head(entry.recordId), current == entry,
                items.contains(where: { $0.id == entry.recordId }) else { throw BackendArrivalW8Delete.Failure.changed }
            }
            let publication = try BackendArrivalW8Delete.publication(entries, scope: scope, actor: actor)
            let pending = try BackendArrivalB9KeeperTransactions.pending(entries: publication.entries, intent: actor.intent(place: "", scope: scope))
            let body = try CloudWire.canonical(pending)
            if let old = try database.first("SELECT body FROM arrival_file_pending WHERE group_id=?", [.text(actor.group)])?.data(0), old != body { throw CloudFailure.idReused }
            // The owner transaction stores exact originals and pending intent before unlink.
            // Keeper files are independently durable first; a failed transaction keeps live bytes.
            try database.transaction {
              for (original, removed) in zip(entries, publication.entries) {
                try prepareRemoval(original: original, removed: removed, intent: actor.intent(place: try ownerPlace(original.recordId), scope: scope), access: access, accepted: nil, generation: nil)
              }
              try database.run("INSERT OR REPLACE INTO arrival_file_pending(group_id,body) VALUES (?,?)", [.text(actor.group), .blob(body)])
            }
            for removed in publication.entries { try finishRemoval(removed, access: access) }
            return .group(.init(id: actor.group, by: actor.by, macName: actor.macName, session: actor.session, agent: actor.agent, at: actor.at, items: items))
          case .remove:
            // The compatible API carries no authenticated service acceptance time. It cannot
            // author a travelling removal or start the 30-day clock on a local timestamp.
            throw BackendArrivalW8Delete.Failure.invalidHistory
          case .removeVerified(let entry, let intent, let generation, let committedAt):
            guard entry.removed != nil, generation.value > 0, committedAt > 0,
              try BackendArrivalW8Delete.intent(entry) == intent else { throw BackendArrivalW8Delete.Failure.invalidHistory }
            if let saved = try database.first("SELECT body FROM arrival_file_delete_receipts WHERE record_id=? AND version_id=?", [.text(entry.recordId), .text(entry.versionId)])?.data(0) {
              guard saved == (try CloudWire.canonical(entry)) else { throw CloudFailure.idReused }
              return .receipt(receipt(entry))
            }
            guard let original = try head(entry.recordId), entry.parents.contains(original.versionId) else { throw BackendArrivalW8Delete.Failure.changed }
            try prepareRemoval(original: original, removed: entry, intent: intent, access: access, accepted: committedAt, generation: generation)
            try finishRemoval(entry, access: access)
            return .receipt(receipt(entry))
          case .bringBack(let items, let destination):
            for item in items {
              let place = try ownerPlace(item.id)
              guard let mark = try marks.mark(at: place),
                (destination == .thisMac && mark.mark == .notOnThisMac) || (destination == .cloud && mark.mark == .onlyOnThisMac) else { throw CloudDeleteRuleError.invalidState }
              try marks.clearMark(at: place)
            }
            return .items(items)
          case .notHere:
            let rows = try currentEntries()
            var result: [CloudNotHereItem] = []
            for entry in rows {
              if let mark = try mark(entry), let item = try item(entry, kind: routeKind) { result.append(.init(item: item, mark: mark.mark, at: mark.at)) }
            }
            return .marks(result)
          case .binGroups:
            let rows = try allRemoved(), byGroup = Dictionary(grouping: rows, by: { $0.2.group })
            let groups = try byGroup.keys.sorted().map { group -> CloudBinGroup in
              guard let members = byGroup[group], let first = members.first else { throw ArrivalFailure.invalidWire }
              let items = try members.compactMap { try item($0.0, kind: routeKind) }
              return .init(id: group, by: first.2.by, macName: "Another of your devices", session: first.2.session, agent: first.2.agent, at: first.2.at, items: items)
            }
            return .groups(groups)
          case .catalog(let entries):
            try lease.require(entries)
            try database.transaction {
              for entry in entries {
                guard access.kinds.contains(entry.kind), entry.storageClass == .brain, entry.removed == nil else {
                  throw BackendArrivalW8Delete.Failure.invalidHistory
                }
                let fingerprint = CloudSyncBytes.hash(try CloudWire.canonical(entry.payload)
                  + Data((entry.normalizedSha256 ?? entry.rawSha256).utf8))
                try remember(entry, fingerprint: fingerprint, published: true)
                // Catalog adoption retains the true original even on a never-placed computer.
                // It does not turn that original into a locally verified head.
              }
            }
            return .done
          case .pending:
            return .pending(try database.rows("SELECT body FROM arrival_file_pending ORDER BY group_id").map { row in
              guard let bytes = row.data(0) else { throw ArrivalFailure.invalidWire }
              let pending = try JSONDecoder().decode(BackendArrivalW8Delete.PendingPublication.self, from: bytes)
              try pending.validate()
              if let saved = try database.first("SELECT pending,receipt FROM arrival_file_accepted WHERE group_id=?",
                [.text(pending.intent.group)]) {
                guard saved.data(0) == bytes, let receipt = saved.data(1) else { throw CloudFailure.idReused }
                let accepted = try JSONDecoder().decode(ArrivalIndexPublished.self, from: receipt)
                _ = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: accepted)
                return .init(entries: pending.entries, intent: pending.intent, publicationReceipt: accepted)
              }
              return pending
            })
          case .recordPublication(let pending, let publication):
            try recordPublication(pending, publication, lease: lease, access: access)
            return .done
          case .published(let pending, let publication):
            try lease.require(pending.entries)
            try BackendArrivalB9KeeperTransactions.requireAcceptedIndex(pending, receipt: publication)
            guard let saved = try database.first("SELECT pending,receipt FROM arrival_file_accepted WHERE group_id=?",
              [.text(pending.intent.group)]),
              saved.data(0) == (try pendingBody(pending)),
              saved.data(1) == (try CloudWire.canonical(publication)) else { throw BackendArrivalW8Delete.Failure.changed }
            let until = try BackendArrivalW8Delete.retentionEnd(publication.committedAt)
            for entry in pending.entries {
              try database.run("UPDATE arrival_file_removed SET accepted=?,generation=? WHERE record_id=? AND group_id=?",
                [.int(publication.committedAt), .text(String(publication.generation.value)), .text(entry.recordId), .text(pending.intent.group)])
              try keeper.database().run("UPDATE bin SET kept_until=? WHERE item_key=? AND kind=?",
                [.int(until), .text(entry.recordId), .text(kind)])
            }
            // Only verified final acknowledgement clears send intent. Retrying after a crash
            // repairs either database before clearing this owner's durable pending action.
            try database.transaction {
              try database.run("INSERT OR IGNORE INTO arrival_file_publication_ack(group_id) VALUES (?)", [.text(pending.intent.group)])
              try database.run("DELETE FROM arrival_file_pending WHERE group_id=?", [.text(pending.intent.group)])
            }
            return .done
          case .restore:
            // This synchronous entry has no immutable material/stage argument. Its actor
            // must resolve G61 before entering its ordinary edit gate; an await here would
            // deadlock that same real writer. No present-day bytes stand in for history.
            throw BackendArrivalW8Delete.Failure.unavailable
          case .useVersion(let record, let version):
            guard let current = try head(record), let bytes = try database.first("SELECT body FROM arrival_file_entries WHERE record_id=? AND version_id=?", [.text(record), .text(version)])?.data(0) else { throw BackendArrivalW8Delete.Failure.changed }
            let selected = try JSONDecoder().decode(ArrivalEntry.self, from: bytes)
            let target = try access.target(current), url = target.segments.reduce(target.root) { $0.appendingPathComponent($1) }
            try retain(entry: selected, destination: url, choosingVersion: true)
            try restore(selected, access: access, modified: now(), replacing: current.rawSha256)
            return .done
          case .purge(let items):
            for item in items {
              guard item.kind == routeKind, try head(item.id) != nil else { throw BackendArrivalW8Delete.Failure.changed }
              let hashes = try keeper.database().rows("SELECT sha256 FROM versions WHERE item_key=? AND kind=? UNION SELECT sha256 FROM bin WHERE item_key=? AND kind=?", [.text(item.id), .text(kind), .text(item.id), .text(kind)]).map { $0.text(0) }
              try keeper.database().transaction {
                try keeper.database().run("DELETE FROM versions WHERE item_key=? AND kind=?", [.text(item.id), .text(kind)])
                try keeper.database().run("DELETE FROM bin WHERE item_key=? AND kind=?", [.text(item.id), .text(kind)])
              }
              for hash in hashes {
                let referenced = try keeper.database().first("SELECT 1 FROM versions WHERE kind=? AND sha256=? UNION SELECT 1 FROM bin WHERE kind=? AND sha256=? LIMIT 1", [.text(kind), .text(hash), .text(kind), .text(hash)])
                if referenced == nil { let url = keeper.contentURL(kind: kind, sha256: hash); guard Darwin.unlink(url.path) == 0 || errno == ENOENT else { throw ArrivalReceiveFailure.diskIO } }
              }
              try database.run("INSERT OR IGNORE INTO arrival_file_purged(record_id) VALUES (?)", [.text(item.id)])
            }
            return .done
          case .putBack:
            // Account-wide union/CAS reconstruction is exclusively W8's .restore path above.
            throw BackendArrivalW8Delete.Failure.invalidHistory
          }
      }
      return try withExtendedLifetime(reservation) { try mutate() }
    }
    public struct PublicationAcknowledgement: Sendable {
      public let ownerId: String
      public let group: String
      public let receipt: ArrivalIndexPublished
    }

    /// Only verified .published actions enter this queue. Accepted-but-unverified receipts
    /// remain in .pending and cannot acknowledge the common publisher.
    public func pendingPublicationAcknowledgements() throws -> [PublicationAcknowledgement] {
      try database.rows("""
        SELECT a.group_id,a.receipt FROM arrival_file_accepted a
        JOIN arrival_file_publication_ack f ON f.group_id=a.group_id
        WHERE f.acknowledged=0 ORDER BY a.group_id
        """).map { row in
          guard let group = row.string(0), let body = row.data(1) else { throw ArrivalFailure.invalidWire }
          return .init(ownerId: routeKind, group: group, receipt: try JSONDecoder().decode(ArrivalIndexPublished.self, from: body))
        }
    }

    public func publicationAcknowledged(_ value: PublicationAcknowledgement) throws {
      guard value.ownerId == routeKind,
        try database.first("SELECT receipt FROM arrival_file_accepted WHERE group_id=?", [.text(value.group)])?.data(0)
          == CloudWire.canonical(value.receipt),
        try database.first("SELECT 1 FROM arrival_file_publication_ack WHERE group_id=?", [.text(value.group)]) != nil else {
        throw BackendArrivalW8Delete.Failure.changed
      }
      try database.run("UPDATE arrival_file_publication_ack SET acknowledged=1 WHERE group_id=?", [.text(value.group)])
    }

    private func pendingBody(_ pending: BackendArrivalW8Delete.PendingPublication) throws -> Data {
      try CloudWire.canonical(BackendArrivalW8Delete.PendingPublication(entries: pending.entries, intent: pending.intent))
    }

    private func recordPublication(_ pending: BackendArrivalW8Delete.PendingPublication,
      _ publication: ArrivalIndexPublished, lease: BackendArrivalW8Delete.Lease, access: OwnerAccess) throws {
      try lease.require(pending.entries)
      guard pending.entries.allSatisfy({ access.kinds.contains($0.kind) && $0.storageClass == .brain }),
        pending.intent.mac == device else { throw BackendArrivalW8Delete.Failure.invalidAuthority }
      let body = try pendingBody(pending)
      let receipt = try CloudWire.canonical(publication)
      _ = try BackendArrivalB9KeeperTransactions.acceptedAt(pending, receipt: publication)
      if let saved = try database.first("SELECT pending,receipt FROM arrival_file_accepted WHERE group_id=?",
        [.text(pending.intent.group)]) {
        guard saved.data(0) == body, saved.data(1) == receipt else { throw CloudFailure.idReused }
        return
      }
      guard try database.first("SELECT body FROM arrival_file_pending WHERE group_id=?",
        [.text(pending.intent.group)])?.data(0) == body else { throw BackendArrivalW8Delete.Failure.changed }
      for entry in pending.entries {
        guard let saved = try database.first("SELECT removed FROM arrival_file_removed WHERE record_id=? AND group_id=?",
          [.text(entry.recordId), .text(pending.intent.group)]), saved.data(0) == (try CloudWire.canonical(entry)) else {
          throw BackendArrivalW8Delete.Failure.changed
        }
      }
      // Persist the exact accepted answer before W8 asks its authenticated history owner.
      // No retention deadline changes until .published carries the verified index context.
      try database.run("INSERT INTO arrival_file_accepted(group_id,pending,receipt) VALUES (?,?,?)",
        [.text(pending.intent.group), .blob(body), .blob(receipt)])
    }

    private func ownerPlace(_ record: String) throws -> String {
      guard let place = try database.first("SELECT path FROM arrival_file_heads WHERE record_id=?", [.text(record)])?.string(0) else { throw ArrivalFailure.unavailable }
      return place
    }
    private func prepareRemoval(original: ArrivalEntry, removed: ArrivalEntry, intent: CloudDeleteIntent, access: OwnerAccess, accepted: Int64?, generation: ArrivalCounter?) throws {
      if let old = try database.first("SELECT original,removed,intent FROM arrival_file_removed WHERE record_id=?", [.text(original.recordId)]) {
        guard old.data(0) == (try CloudWire.canonical(original)), old.data(1) == (try CloudWire.canonical(removed)), old.data(2) == (try CloudWire.canonical(intent)) else { throw BackendArrivalW8Delete.Failure.changed }
        return
      }
      guard original.normalizedSha256 == nil, original.payload.raw["type"].string == "file", original.storageClass == .brain else { throw ArrivalFailure.unavailable }
      let target = try access.target(original), url = target.segments.reduce(target.root) { $0.appendingPathComponent($1) }
      guard try verify(original, destination: url) else { throw BackendArrivalW8Delete.Failure.changed }
      try retain(entry: removed, destination: url)
      guard let kept = try keeper.version(itemKey: original.recordId, sha256: original.rawSha256) else { throw ArrivalReceiveFailure.ownerVerification }
      try keeper.database().run("""
        INSERT OR REPLACE INTO bin(item_key,kind,name,place,path,removed_at,device,bytes,sha256,kept_until,shown) VALUES (?,?,?,?,?,?,?,?,?,?,1)
        """, [.text(original.recordId), .text(kind), .text(kept.name), .optional(kept.place), .text(try ownerPlace(original.recordId)),
        .int(intent.at), .text(intent.mac), .int(kept.bytes), .text(kept.sha256), .int(try accepted.map(BackendArrivalW8Delete.retentionEnd) ?? Int64.max)])
      try database.run("INSERT OR REPLACE INTO arrival_file_removed(record_id,original,removed,intent,group_id,accepted,generation) VALUES (?,?,?,?,?,?,?)",
        [.text(original.recordId), .blob(try CloudWire.canonical(original)), .blob(try CloudWire.canonical(removed)), .blob(try CloudWire.canonical(intent)), .text(intent.group),
        accepted.map(DeckMemorySQL.int) ?? .null, generation.map { .text(String($0.value)) } ?? .null])
    }
    private func finishRemoval(_ removed: ArrivalEntry, access: OwnerAccess) throws {
      if let receipt = try database.first("SELECT body FROM arrival_file_delete_receipts WHERE record_id=? AND version_id=?", [.text(removed.recordId), .text(removed.versionId)])?.data(0) {
        guard receipt == (try CloudWire.canonical(removed)) else { throw CloudFailure.idReused }
        return
      }
      guard let saved = try database.first("SELECT original,intent FROM arrival_file_removed WHERE record_id=?", [.text(removed.recordId)]),
        let bytes = saved.data(0), let intentBytes = saved.data(1) else { throw ArrivalFailure.unavailable }
      let original = try JSONDecoder().decode(ArrivalEntry.self, from: bytes), intent = try JSONDecoder().decode(CloudDeleteIntent.self, from: intentBytes)
      try access.check()
      let target = try access.target(original), root = try BackendArrivalW1Projects.Files.Directory(target.root, create: false)
      let parent = try root.child(Array(target.segments.dropLast()), create: false)
      guard let name = target.segments.last else { throw ArrivalReceiveFailure.unsafePath }
      if intent.scope == .everywhere {
        if let hash = try parent.existingHash(name) {
          guard hash == original.rawSha256 else { throw BackendArrivalW8Delete.Failure.changed }
          guard unlinkat(parent.fd, name, 0) == 0 else { throw ArrivalReceiveFailure.diskIO }
        }
        try BackendArrivalW1Projects.Files.Directory.sync(parent.fd)
        guard try parent.existingHash(name) == nil else { throw ArrivalReceiveFailure.ownerVerification }
      }
      try marks.putMark(.init(place: try ownerPlace(original.recordId), mark: intent.scope == .cloud ? .onlyOnThisMac : .notOnThisMac, at: intent.at))
      try database.run("INSERT OR REPLACE INTO arrival_file_delete_receipts(record_id,version_id,body) VALUES (?,?,?)", [.text(removed.recordId), .text(removed.versionId), .blob(try CloudWire.canonical(removed))])
    }
    private func restore(_ entry: ArrivalEntry, access: OwnerAccess, modified: Int64, replacing: String? = nil) throws {
      guard entry.normalizedSha256 == nil, entry.payload.raw["type"].string == "file", keeper.contentURL(kind: kind, sha256: entry.rawSha256).isFileURL else { throw ArrivalFailure.unavailable }
      let target = try access.target(entry), root = try BackendArrivalW1Projects.Files.Directory(target.root, create: false)
      let parent = try root.child(Array(target.segments.dropLast()), create: true)
      guard let name = target.segments.last else { throw ArrivalReceiveFailure.unsafePath }
      let temporary = ".arrival-put-back-" + UUID().uuidString
      let input = try BackendArrivalProjects.openRegular(keeper.contentURL(kind: kind, sha256: entry.rawSha256))
      defer { Darwin.close(input) }
      let output = try parent.file(temporary, flags: O_WRONLY | O_CREAT | O_EXCL)
      defer { Darwin.close(output); _ = unlinkat(parent.fd, temporary, 0) }
      var offset: Int64 = 0
      while offset < entry.rawBytes.value {
        let bytes = try BackendArrivalW1Projects.Files.Directory.read(input, offset: offset, maximum: Int(min(Int64(CloudArrivalBundle.readBufferBytes), entry.rawBytes.value - offset)))
        guard !bytes.isEmpty else { throw ArrivalReceiveFailure.ownerVerification }
        try BackendArrivalW1Projects.Files.Directory.write(output, offset: offset, bytes: bytes); offset += Int64(bytes.count)
      }
      guard try BackendArrivalW1Projects.Files.Directory.digest(input).hash == entry.rawSha256 else { throw ArrivalReceiveFailure.ownerVerification }
      try BackendArrivalW1Projects.Files.Directory.metadata(output, mode: target.mode, modified: modified)
      try BackendArrivalW1Projects.Files.Directory.sync(output)
      try access.check()
      // Restoration never overwrites newer active bytes; a matching already-restored file is idempotent.
      if let existing = try parent.existingHash(name), existing != entry.rawSha256 && existing != replacing { throw BackendArrivalW8Delete.Failure.changed }
      guard renameat(parent.fd, temporary, parent.fd, name) == 0 else { throw ArrivalReceiveFailure.diskIO }
      try BackendArrivalW1Projects.Files.Directory.sync(parent.fd)
      guard try parent.hash(name) == entry.rawSha256 else { throw ArrivalReceiveFailure.ownerVerification }
    }
    public func verify(_ entry: ArrivalEntry, destination: URL) throws -> Bool {
      let disk = BackendArrivalProjects.Disk.local
      let node = try disk.node(destination)
      switch entry.payload.raw["type"].string {
      case "directory":
        return node.type == .directory && (node.mode & 0o777) == (Int(entry.payload.raw["mode"].number ?? 384) & 0o777)
          && node.modifiedAt == Int64(exactly: entry.payload.raw["mtime"].number ?? Double(entry.modifiedAt))
      case "file":
        guard node.type == .file, entry.normalizedSha256 == nil else { throw ArrivalFailure.unavailable }
        return try disk.hash(destination) == entry.rawSha256 && node.bytes == entry.rawBytes.value
          && (node.mode & 0o777) == (Int(entry.payload.raw["mode"].number ?? 384) & 0o777)
          && node.modifiedAt == Int64(exactly: entry.payload.raw["mtime"].number ?? Double(entry.modifiedAt))
          && disk.node(destination) == node
      default: throw ArrivalFailure.unavailable
      }
    }
  }
}
