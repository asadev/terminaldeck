import Foundation
import Darwin
import TerminalDeckNativeCore

/// Shared actual pipe/process-group primitive for readiness/package-manager
/// jobs. Privileged callers supply argv/env/cwd directly; no shell string is
/// assembled, no command is inferred, and initialization starts no process.
public final class BackendDevProcessExecutor: Sendable {
    private let executor = BackendGitPipeExecutor()
    public init() {}
    public func run(command: String, arguments: [String], environment: [String: String], cwd: String,
                    timeoutMilliseconds: Int, maximumBytes: Int = 16 * 1024 * 1024) async throws -> BackendGitOutcome {
        try await executor.run(BackendGitExecutionPlan(command: command, arguments: arguments, environment: environment, cwd: cwd),
            timeout: timeoutMilliseconds, maximum: maximumBytes)
    }
}

/// A retained child of the real executor. It survives account attachment detach and releases
/// its claim only when the operating system reports this exact child exited.
public protocol BackendArrivalB8Child: Sendable {
  var runId: String { get }
  var confirmedExited: Bool { get }
  var processID: Int32? { get }
  func onExit(_ callback: @escaping @Sendable () -> Void)
}

public protocol BackendArrivalB8FencedChild: BackendArrivalB8Child {
  func fenceAndConfirmExit() async throws
}

public extension BackendArrivalB8Child { var processID: Int32? { nil } }

public final class BackendArrivalB8Process: BackendArrivalB8Child, @unchecked Sendable {
  public let runId: String
  private let lock = NSLock()
  private var child: NativeChild?
  private var pid: Int32?
  private var parentExited = false
  private var exited = false
  private var exitHandler: (@Sendable () -> Void)?
  init(runId: String) { self.runId = runId }
  func bind(_ child: NativeChild) {
    lock.withLock { self.child = parentExited ? nil : child; pid = child.pid }
    completeIfAbsent()
  }
  func finished() {
    lock.withLock { parentExited = true; child = nil }
    completeIfAbsent()
  }
  private func completeIfAbsent() {
    let callback = lock.withLock { () -> (@Sendable () -> Void)? in
      guard !exited, parentExited, let pid else { return nil }
      // NativeChild owns/reaps its process group. A parent exit alone is not proof the item ended.
      guard Darwin.kill(-pid, 0) == -1, errno == ESRCH else { return nil }
      exited = true
      let callback = exitHandler
      exitHandler = nil
      return callback
    }
    callback?()
  }
  public func onExit(_ callback: @escaping @Sendable () -> Void) {
    let already = lock.withLock { () -> Bool in
      if exited { return true }
      exitHandler = callback
      return false
    }
    if already { callback() } else { completeIfAbsent() }
  }
  public var processID: Int32? { lock.withLock { pid } }
  public var confirmedExited: Bool {
    completeIfAbsent()
    return lock.withLock { exited }
  }
}

extension BackendDevProcessExecutor {
  /// Called synchronously under BackendDevServers' exclusive launch reservation AND Fence.
  /// No shell interpolation and no termination API is exposed to an arrival attachment.
  public func arrivalB8Spawn(_ invocation: BackendArrivalBackgroundInvocation,
    runId: String, inheritedEnvironment: [String: String] = [:]) throws -> BackendArrivalB8Process {
    guard try Self.arrivalB8PortsAvailable(invocation.ports) else { throw BackendArrivalB8Failure.busy }
    let process = BackendArrivalB8Process(runId: runId)
    let environment = inheritedEnvironment.merging(invocation.environment) { _, declared in declared }
    let spec = NativeChild.Spec(invocation.executable, invocation.arguments, environment: environment,
      cwd: invocation.cwd, input: .none, output: .discard, errors: .discard)
    let child = try NativeChild.start(spec, exit: { _ in process.finished() })
    process.bind(child)
    return process
  }
}

extension BackendDevProcessExecutor {
  /// This error proves that this primitive did not attempt a spawn. Other errors
  /// from a launch callback remain ambiguous and must retain the owner's reservation.
  public enum ArrivalSpawnUnavailable: Error, Equatable, Sendable {
    case nativeGroupFencing, expiredPermit, portsUnavailable
  }

  /// G31. The receipt and permit stay V2 all the way to the physical boundary.
  public func arrivalSpawn(_ invocation: BackendArrivalBackgroundInvocation,
    runId: String, lease: BackendArrivalBackgroundLeaseV2,
    permit: any BackendArrivalBackgroundLaunchPermit,
    inheritedEnvironment: [String: String]) throws -> any BackendArrivalB8Child {
    try Self.arrivalValidate(lease, invocation: invocation)
    guard !runId.isEmpty, !runId.contains("\0") else { throw ArrivalFailure.invalidWire }
    guard let physical = permit as? any BackendArrivalBackgroundPhysicalPermitV2 else {
      return try permit.withLaunch { throw ArrivalSpawnUnavailable.nativeGroupFencing }
    }
    guard physical.lease == lease else { throw ArrivalFailure.identityMismatch }
    let portsAvailable: Bool
    do { portsAvailable = try Self.arrivalB8PortsAvailable(invocation.ports) }
    catch { throw ArrivalSpawnUnavailable.portsUnavailable }
    guard portsAvailable else { throw ArrivalSpawnUnavailable.portsUnavailable }
    let process = BackendArrivalOwnedProcess(runId: runId, permit: physical)
    try process.spawn(invocation, environment: inheritedEnvironment)
    return process
  }

  static func arrivalValidate(_ lease: BackendArrivalBackgroundLeaseV2,
    invocation: BackendArrivalBackgroundInvocation) throws {
    try CloudArrivalWire.uuid(lease.leaseId)
    try CloudArrivalWire.uuid(lease.deviceId)
    try CloudArrivalWire.uuid(lease.requestId)
    try CloudArrivalWire.hash(lease.definitionHash)
    guard try ArrivalCounter(decimal: lease.fence) > .zero,
      !lease.itemId.isEmpty, !lease.itemId.contains("\0"),
      lease.itemId.utf16.count <= CloudArrivalWire.maximumControlBytes else { throw ArrivalFailure.invalidWire }
    guard invocation.executable.hasPrefix("/"), !invocation.executable.contains("\0"),
      invocation.cwd.hasPrefix("/"), !invocation.cwd.contains("\0"),
      invocation.arguments.allSatisfy({ !$0.contains("\0") }),
      invocation.environment.allSatisfy({ !$0.key.isEmpty && !$0.key.contains("=")
        && !$0.key.contains("\0") && !$0.value.contains("\0") }),
      Set(invocation.ports).count == invocation.ports.count,
      invocation.ports.allSatisfy({ (1...65535).contains($0) }) else {
      throw BackendArrivalBackgroundFailure.invalidDefinition
    }
  }
}

extension BackendDevProcessExecutor {
  public static func arrivalB8PortsAvailable(_ ports: [Int]) throws -> Bool {
    for port in ports {
      guard (1...65535).contains(port) else { throw BackendArrivalBackgroundFailure.invalidDefinition }
      for family in [AF_INET, AF_INET6] {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BackendArrivalB8Failure.ownerUnavailable }
        let result: Int32
        if family == AF_INET {
          var address = sockaddr_in()
          address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
          address.sin_family = sa_family_t(AF_INET)
          address.sin_port = UInt16(port).bigEndian
          result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
          }
        } else {
          var address = sockaddr_in6()
          address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
          address.sin6_family = sa_family_t(AF_INET6)
          address.sin6_port = UInt16(port).bigEndian
          var only = Int32(1)
          guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &only, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(fd)
            throw BackendArrivalB8Failure.ownerUnavailable
          }
          result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
          }
        }
        let error = errno
        close(fd)
        if result != 0 {
          if error == EADDRINUSE { return false }
          throw BackendArrivalB8Failure.ownerUnavailable
        }
      }
    }
    return true
  }
}

/// Uses the existing PTY pre-exec gate and reaper. The unreaped root pins its process-group
/// number until every executable member is gone; neither a recycled PID nor parent exit is proof.
final class BackendArrivalOwnedProcess: BackendArrivalB8FencedChild, @unchecked Sendable {
  let runId: String
  private let queue = DispatchQueue(label: "dev.terminaldeck.arrival.process", qos: .utility)
  private let lock = NSLock()
  private let permit: any BackendArrivalBackgroundPhysicalPermitV2
  private var child: BackendPTYProcess?
  private var identity: BackendHOSTOrphanIdentity?
  private var ended = false
  private var fenced = false
  private var handler: (@Sendable () -> Void)?
  private var waiters: [CheckedContinuation<Void, Error>] = []
  private var deadline: Task<Void, Never>?
  private var observer: UUID?

  init(runId: String, permit: any BackendArrivalBackgroundPhysicalPermitV2) {
    self.runId = runId; self.permit = permit
  }
  var processID: Int32? { lock.withLock { identity?.pid } }
  var confirmedExited: Bool { lock.withLock { ended } }
  func onExit(_ callback: @escaping @Sendable () -> Void) {
    let complete = lock.withLock { if ended { return true }; handler = callback; return false }
    if complete { callback() }
  }
  func spawn(_ invocation: BackendArrivalBackgroundInvocation, environment: [String: String]) throws {
      // Spawn on the caller's thread: its real writer reservation may already hold account locks.
      let values = environment.merging(invocation.environment) { _, declared in declared }
      let started = try permit.withLaunch {
        try BackendPTYProcess.spawn(command: invocation.executable, args: invocation.arguments,
          environment: values, cwd: invocation.cwd, cols: 80, rows: 24, queue: queue, beforeExec: { [self] pid in
            guard permit.remainingMilliseconds > 0 else { throw BackendDevProcessExecutor.ArrivalSpawnUnavailable.expiredPermit }
            guard let info = try BackendHOSTOrphanDarwin.bsd(pid), info.pbi_ppid == UInt32(getpid()),
              info.pbi_pgid == UInt32(pid), info.pbi_uid == geteuid() else {
              throw BackendArrivalB8Failure.ownerUnavailable
            }
            let original = BackendHOSTOrphanDarwin.identity(info, words: [], zombie: false)
            lock.withLock { identity = original }
          })
      }
      queue.sync {
        child = started
        started.beforeReap = { [self] pid in groupStopped(pid) }
        started.onExit = { [self] _ in finished() }
        started.start()
        observer = permit.observeDeadline { [weak self] in self?.queue.async { [weak self] in self?.armDeadline() } }
      }
  }
  private func armDeadline() {
    deadline?.cancel()
    guard !confirmedExited, !fenced else { return }
    let remaining = permit.remainingMilliseconds
    if remaining <= 0 { stop(); return }
    deadline = Task { [weak self] in
      do { try await ContinuousClock().sleep(for: .milliseconds(remaining)) } catch { return }
      guard let self else { return }
      self.queue.async { [weak self] in self?.armDeadline() }
    }
  }
  private func stop() {
    guard !confirmedExited, let original = lock.withLock({ identity }), let child, !child.exited else { return }
    fenced = true
    deadline?.cancel(); deadline = nil
    // Parent ownership is authoritative even when libproc cannot reopen a zombie (ESRCH).
    // The same serial reaper cannot collect this child while this signal is delivered.
    var status = siginfo_t()
    guard waitid(P_PID, id_t(original.pid), &status, WEXITED | WNOHANG | WNOWAIT) == 0 else { return }
    _ = Darwin.kill(-original.pid, SIGKILL)
  }
  private func groupStopped(_ pid: Int32) -> Bool {
    guard let original = lock.withLock({ identity }), original.pid == pid else { return false }
    var status = siginfo_t()
    guard waitid(P_PID, id_t(pid), &status, WEXITED | WNOHANG | WNOWAIT) == 0,
      status.si_pid == pid else { return false }
    // WNOWAIT proves this is still our uncollected child, pinning its group number through the census.
    // A zombie-only group can reject signals with EPERM. Only the exhaustive live-member check proves exit.
    _ = Darwin.kill(-pid, SIGKILL)
    let size = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pid), nil, 0)
    guard size >= 0 else { return false }
    var members = [Int32](repeating: 0, count: max(16, Int(size) / MemoryLayout<Int32>.size + 16))
    let bytes = members.withUnsafeMutableBytes {
      proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pid), $0.baseAddress, Int32($0.count))
    }
    guard bytes >= 0, Int(bytes) < members.count * MemoryLayout<Int32>.size,
      Int(bytes) % MemoryLayout<Int32>.size == 0 else { return false }
    for member in members.prefix(Int(bytes) / MemoryLayout<Int32>.size) where member > 0 && member != pid {
      do {
        guard let info = try BackendHOSTOrphanDarwin.bsd(member) else { return false }
        if info.pbi_pgid == UInt32(pid),
          info.pbi_status != UInt32(SZOMB) { return false }
      } catch { return false }
    }
    return true
  }
  private func finished() {
    let callback = lock.withLock { ended = true; let value = handler; handler = nil; return value }
    deadline?.cancel(); deadline = nil
    if let observer { permit.removeDeadlineObserver(observer); self.observer = nil }
    child = nil
    let waiting = waiters; waiters.removeAll()
    for waiter in waiting { waiter.resume() }
    permit.executionEnded()
    callback?()
  }
  func fenceAndConfirmExit() async throws {
    try await withCheckedThrowingContinuation { continuation in
      queue.async { [self] in
        if confirmedExited { continuation.resume(); return }
        waiters.append(continuation)
        stop()
      }
    }
  }
}
