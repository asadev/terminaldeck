import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

/// The actual graph supplies its revision/keeper/edit ports here. A missing binding is an
/// unavailable active lane, never a successful empty inventory or a second browser graph.
@MainActor
@objc(TDArrivalW5BrowserFactory)
final class NativeArrivalW5BrowserFactory: NSObject, NativeArrivalBrowserFactory {
  typealias BindOwners = @MainActor @Sendable (NativeArrivalWaveContext, NativeCompositionBrowser,
    NativeCloudBrowserPasswordsOwners, BackendArrivalW5Browser.Authority) async throws -> BackendArrivalW5Browser.Owners

  static var bindOwners: BindOwners?

  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalComposition.Attachment {
    try await makeIfActive(enabled: context.shared.capabilities.enabled,
      entitled: context.shared.capabilities.storageEntitled, ownersAvailable: context.owners != nil) {
      try await context.shared.check()
      guard let owners = context.owners, let bindOwners else {
        throw BackendArrivalW5Browser.Failure.ownerBindingsUnavailable
      }
      let browser = try owners.browser()
      guard browser.started, let passwords = browser.passwords else {
        throw BackendArrivalW5Browser.Failure.ownerBindingsUnavailable
      }
      guard NativeArrivalWavePresentation.shared.browserPasswords == nil else {
        throw ArrivalReceiveFailure.ownerBusy
      }
      let authority = BackendArrivalW5Browser.Authority(lifetime: context.shared.lifetime,
        current: { try await context.shared.check() })
      // The same profiles/passwords and the same sealed keeper go to Arrival and the existing
      // optional legacy handover. Construction does not open either store or install a watcher.
      let passwordOwners = NativeCloudBrowserPasswordsOwners.live(profiles: browser.profiles,
        passwords: passwords, stateRoot: NativeProjectSecretFiles.stateRoot(context.dataRoot),
        gate: {
          do { try await authority.check() }
          catch { return false }
          return await NativeProjectSecretFiles.deleteRuleGate()
        }, removeCompared: { expected in
          try await authority.check()
          let removed = try await BackendArrivalW5Browser.$mutationAuthority.withValue(authority) {
            try await passwords.arrivalRemoveCompared(expected, lifetime: authority.lifetime)
          }
          try await authority.check()
          return removed
        }, changes: { changed in
          let task = Task {
            let stream = await passwords.arrivalChanges()
            // Registration precedes this wake-up, so a save during subscription cannot be lost
            // between the first complete scan and the observation's installation.
            guard !Task.isCancelled else { return }
            changed()
            for await _ in stream {
              guard !Task.isCancelled else { return }
              changed()
            }
          }
          return { task.cancel() }
        }, macName: { await NativeProjectSecretFiles.macName($0) },
        serviceClock: { await NativeProjectSecretFiles.deleteIdentity()?.at },
        now: { Int64(Date().timeIntervalSince1970 * 1000) })

      // The supplier receives browser.dataBridge for profile-scoped logical cookies/site state.
      // A list of site names is not site data, and capped UI history is not exhaustive coverage.
      let supplied = try await bindOwners(context, browser, passwordOwners, authority)
      guard let sameKeeper = supplied.passwords.store as? BackendProjectSecretFilesSavedDeleteOwner,
        sameKeeper === passwordOwners.store else {
        await supplied.stop()
        throw BackendArrivalW5Browser.Failure.ownerBindingsUnavailable
      }
      let presentation = NativeArrivalW5BrowserPresentationLease(passwordOwners)
      let startDrain = NativeArrivalW5BrowserStartDrain()
      let signals = NativeArrivalW5BrowserSignals(passwords: passwordOwners, upstream: supplied.changes)
      let joined = BackendArrivalW5Browser.Owners(browser: supplied.browser, passwords: supplied.passwords,
        history: supplied.history, content: supplied.content, manual: supplied.manual, tools: supplied.tools,
        start: {
          try await startDrain.perform {
            try await authority.check()
            // The same keeper is admitted once, and stop drains admission before sealing it.
            try await supplied.start()
            try await authority.check()
            try await presentation.publish()
          }
        }, changes: { try await signals.stream() },
        changed: { kind in await context.shared.engine.sourceChanged(kind) },
        event: supplied.event, catalog: supplied.catalog, failure: supplied.failure,
        stop: {
          authority.invalidate()
          await startDrain.stop()
          await passwords.arrivalB7Drain(authority)
          await signals.stop()
          await supplied.stop()
          await passwordOwners.store.use(keys: nil)
          await presentation.detach()
        })
      let lane = BackendArrivalW5Browser(owners: joined, authority: authority)
      do {
        try await authority.check()
        return lane.attachment()
      } catch { await lane.stop(); throw error }
    }
  }

  /// The frozen Attachment return type is nonoptional; an empty contribution has no ports,
  /// claims no kind and performs no IO. Only the authenticated service opens the active branch.
  static func makeIfActive(enabled: Bool, entitled: Bool, ownersAvailable: Bool,
    assemble: @MainActor () async throws -> BackendArrivalComposition.Attachment) async throws
    -> BackendArrivalComposition.Attachment {
    guard enabled, entitled, ownersAvailable else { return .init(id: "w5") }
    return try await assemble()
  }
}

/// Detaching an old account must never erase a replacement account's presentation owner.
@MainActor
final class NativeArrivalW5BrowserPresentationLease {
  private let owners: NativeCloudBrowserPasswordsOwners
  private let presentation: NativeArrivalWavePresentation
  init(_ owners: NativeCloudBrowserPasswordsOwners,
    presentation: NativeArrivalWavePresentation = .shared) {
    self.owners = owners; self.presentation = presentation
  }
  func publish() throws {
    if let current = presentation.browserPasswords, current.store !== owners.store {
      throw ArrivalReceiveFailure.ownerBusy
    }
    presentation.browserPasswords = owners
  }
  func detach() {
    if presentation.browserPasswords?.store === owners.store { presentation.browserPasswords = nil }
  }
}

/// One owned observation fan-in; password events carry no site, username, value or record id.
/// stop cancels and drains both sources; it does not stop the browser or the legacy secrets graph.
private actor NativeArrivalW5BrowserSignals {
  let passwords: NativeCloudBrowserPasswordsOwners
  let upstream: @Sendable () async throws -> AsyncThrowingStream<String, Error>
  private var task: Task<Void, Never>?
  private var passwordTask: Task<Void, Never>?
  private var cancelPasswords: (@Sendable () -> Void)?
  private var passwordWake: AsyncStream<Void>.Continuation?
  private let pending = NativeArrivalW5BrowserPendingKinds()
  private var stopped = false
  private var starting = false

  init(passwords: NativeCloudBrowserPasswordsOwners,
    upstream: @escaping @Sendable () async throws -> AsyncThrowingStream<String, Error>) {
    self.passwords = passwords; self.upstream = upstream
  }

  func stream() async throws -> AsyncThrowingStream<String, Error> {
    guard !stopped else { throw CancellationError() }
    guard task == nil, !starting else { throw BackendArrivalW5Browser.Failure.busy }
    starting = true
    defer { starting = false }
    let source = try await upstream()
    guard !stopped else { throw CancellationError() }
    let wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    passwordWake = wake.continuation
    cancelPasswords = passwords.changes { wake.continuation.yield(()) }
    passwordTask = Task { [pending] in
      do {
        for await _ in wake.stream {
          try Task.checkCancellation()
          try await pending.send("browser-logins")
        }
      } catch is CancellationError {
        // The owner cancels this exact observation during detach.
      } catch { await pending.fail() }
    }
    task = Task { [pending] in
      do {
        for try await kind in source {
          try Task.checkCancellation()
          try await pending.send(kind)
        }
        await pending.fail()
      } catch is CancellationError {
        // stop closes the pending consumer after cancelling both producers.
      } catch { await pending.fail() }
    }
    return AsyncThrowingStream(unfolding: { [pending] in try await pending.next() })
  }

  func stop() async {
    guard !stopped else { return }
    stopped = true
    cancelPasswords?(); cancelPasswords = nil
    let running = task; task = nil
    let passwordRunning = passwordTask; passwordTask = nil
    running?.cancel()
    passwordRunning?.cancel()
    passwordWake?.finish(); passwordWake = nil
    await pending.stop()
    await running?.value
    await passwordRunning?.value
  }
}

/// At most one pending wake-up for each kind. A flood of browser changes cannot evict the
/// only history/password event, and no unbounded per-event task or queue is needed.
actor NativeArrivalW5BrowserPendingKinds {
  private var kinds: Set<String> = []
  private var waiter: CheckedContinuation<String?, Error>?
  private var stopped = false
  private var failed = false

  func send(_ kind: String) throws {
    guard !stopped else { return }
    guard BackendArrivalW5Browser.kinds.contains(kind) else { throw BackendArrivalW5Browser.Failure.invalidEntry }
    if let waiting = waiter { waiter = nil; waiting.resume(returning: kind) }
    else { kinds.insert(kind) }
  }
  func next() async throws -> String? {
    if stopped { return nil }
    if failed { throw BackendArrivalW5Browser.Failure.sourceObservation }
    if let kind = kinds.sorted().first { kinds.remove(kind); return kind }
    guard waiter == nil else { throw BackendArrivalW5Browser.Failure.busy }
    return try await withCheckedThrowingContinuation { waiter = $0 }
  }
  func fail() {
    guard !stopped else { return }
    failed = true
    let waiting = waiter; waiter = nil
    waiting?.resume(throwing: BackendArrivalW5Browser.Failure.sourceObservation)
  }
  func stop() {
    stopped = true
    kinds.removeAll()
    let waiting = waiter; waiter = nil
    waiting?.resume(returning: nil)
  }
}

/// Admission may await the existing secrets graph. Stop waits for this owned start so a late
/// activation cannot reopen the keeper after stop has sealed it. No other graph work is drained.
actor NativeArrivalW5BrowserStartDrain {
  private var stopped = false
  private var active = 0
  private var waiters: [CheckedContinuation<Void, Never>] = []
  func perform(_ operation: @Sendable () async throws -> Void) async throws {
    guard !stopped else { throw CancellationError() }
    active += 1
    do { try await operation(); leave() }
    catch { leave(); throw error }
  }
  private func leave() {
    active -= 1
    if active == 0 {
      let waiting = waiters; waiters = []
      for waiter in waiting { waiter.resume() }
    }
  }
  func stop() async {
    stopped = true
    guard active > 0 else { return }
    await withCheckedContinuation { waiters.append($0) }
  }
}
