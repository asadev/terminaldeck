import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Written only. The real watcher owns all subscriptions; only Git and the OS
/// event port are injected. Every path is temporary, and no child process runs.
@MainActor
final class ArrivalG16Tests: XCTestCase {
  func testConstructionDoesNotAcquireOrReadAnything() async throws {
    let f = try Fixture()
    let count = await f.service.count
    let calls = await f.git.calls
    XCTAssertEqual(count, 0)
    XCTAssertEqual(calls, 0)
    XCTAssertEqual(f.events.starts, 0)
    try f.close()
  }

  func testTwoTokensCoexistWithUIWithoutSharingRPCOwnerID() async throws {
    let f = try Fixture()
    let attachment = UUID()
    let ui = NativeRPCContext(caller: .nativeApp, ownerID: attachment.uuidString)
    _ = try await f.service.watchGit(cwd: f.one.path, context: ui)
    let a = try await f.service.arrivalAcquire(roots: [f.one], ownerId: attachment)
    let b = try await f.service.arrivalAcquire(roots: [f.one], ownerId: attachment)
    XCTAssertNotEqual(a, b)
    let count = await f.service.count
    XCTAssertEqual(count, 1)
    XCTAssertEqual(f.events.starts, 1)
    let contexts = f.scopes.contexts
    let arrivals = Set(contexts.filter { $0.caller == .internalEngine }.map(\.ownerID))
    XCTAssertEqual(arrivals.count, 2)
    XCTAssertFalse(arrivals.contains(ui.ownerID))
    await f.service.arrivalRelease(a)
    await f.service.arrivalRelease(b)
    XCTAssertEqual(f.events.activeCount, 1)
    await f.service.unwatch(cwd: f.one.path, ownerID: ui.ownerID)
    XCTAssertEqual(f.events.activeCount, 0)
    try f.close()
  }

  func testPartialStreamFailureRollsBackOnlyThisTokensRoots() async throws {
    let f = try Fixture()
    _ = try await f.service.watchGit(cwd: f.one.path, context: f.ui)
    let retained = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    f.events.failRoot = f.two.path
    do {
      _ = try await f.service.arrivalAcquire(roots: [f.one, f.three, f.two], ownerId: UUID())
      XCTFail("The failed stream must refuse the whole acquisition")
    } catch {}
    let count = await f.service.count
    XCTAssertEqual(count, 1)
    XCTAssertEqual(f.events.activeRoots, [f.one.path])
    XCTAssertEqual(f.events.stoppedRoots, [f.three.path])
    await f.service.arrivalRelease(retained)
    XCTAssertEqual(f.events.activeCount, 1)
    await f.service.removeOwner(f.ui.ownerID)
    XCTAssertEqual(f.events.activeCount, 0)
    try f.close()
  }

  func testMissingLaterRootRollsBackEarlierRootAndLeavesUI() async throws {
    let f = try Fixture()
    _ = try await f.service.watchGit(cwd: f.one.path, context: f.ui)
    do {
      _ = try await f.service.arrivalAcquire(roots: [f.two, f.base.appendingPathComponent("missing")], ownerId: UUID())
      XCTFail("Unreadable is not a complete empty inventory")
    } catch {}
    XCTAssertEqual(f.events.activeRoots, [f.one.path])
    XCTAssertEqual(f.events.stoppedRoots, [f.two.path])
    await f.service.removeOwner(f.ui.ownerID)
    try f.close()
  }

  func testGitFailureRefusesAcquisitionInsteadOfClaimingEmpty() async throws {
    let f = try Fixture()
    await f.git.setMode(.missing)
    do {
      _ = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
      XCTFail("Missing Git is not successful coverage")
    } catch {}
    let count = await f.service.count
    XCTAssertEqual(count, 0)
    XCTAssertEqual(f.events.activeCount, 0)
    try f.close()
  }

  func testIncompleteGitMetadataCannotMasqueradeAsCompleteWatch() async throws {
    let f = try Fixture()
    await f.git.setMode(.incompleteMetadata)
    _ = try await f.service.watchGit(cwd: f.one.path, context: f.ui)
    do {
      _ = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
      XCTFail("A best-effort UI metadata list is not complete Arrival acquisition")
    } catch let error as NativeRPCError { XCTAssertEqual(error.code, "file-watch") }
    XCTAssertEqual(f.events.activeRoots, [f.one.path])
    await f.service.removeOwner(f.ui.ownerID)
    try f.close()
  }

  func testExplicitZeroRootsIsIndependentAndDoesNotAdoptUIInventory() async throws {
    let f = try Fixture()
    _ = try await f.service.watchGit(cwd: f.one.path, context: f.ui)
    let zero = try await f.service.arrivalAcquire(roots: [], ownerId: UUID())
    let delivered = expectation(description: "A zero-root lease must not borrow an open panel")
    delivered.isInverted = true
    _ = try await f.service.observeGit(arrivalToken: zero) { _, _ in delivered.fulfill() }
    try f.events.emit(f.one.path)
    await fulfillment(of: [delivered], timeout: 0.6)
    await f.service.arrivalRelease(zero)
    XCTAssertEqual(f.events.activeRoots, [f.one.path])
    await f.service.removeOwner(f.ui.ownerID)
    try f.close()
  }

  func testReadablePlainFolderCanBeWatchedForNewRepositories() async throws {
    let f = try Fixture()
    await f.git.setMode(.plainFolder)
    let token = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    XCTAssertEqual(f.events.activeRoots, [f.one.path])
    await f.service.arrivalRelease(token)
    XCTAssertEqual(f.events.activeCount, 0)
    try f.close()
  }

  func testDuplicateAndCanonicalAliasRootsAcquireOneMembership() async throws {
    let f = try Fixture()
    let alias = f.base.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: f.one)
    let token = try await f.service.arrivalAcquire(roots: [f.one, alias, f.one], ownerId: UUID())
    XCTAssertEqual(f.events.starts, 1)
    await f.service.arrivalRelease(token)
    XCTAssertEqual(f.events.stoppedRoots, [f.one.path])
    try f.close()
  }

  func testRemovingUIOwnerCannotRemoveArrivalMembershipEvenWithItsContextString() async throws {
    let f = try Fixture()
    let token = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    let internalID = try XCTUnwrap(f.scopes.contexts.first?.ownerID)
    await f.service.removeOwner(internalID)
    await f.service.unwatch(cwd: f.one.path, ownerID: internalID)
    XCTAssertEqual(f.events.activeCount, 1)
    await f.service.arrivalRelease(token)
    XCTAssertEqual(f.events.activeCount, 0)
    try f.close()
  }

  func testAccountStopLeavesOtherAttachmentAndUnrelatedUIWatchAlive() async throws {
    let f = try Fixture()
    _ = try await f.service.watchGit(cwd: f.three.path, context: f.ui)
    let a = try await f.service.arrivalAcquire(roots: [f.one, f.two], ownerId: UUID())
    let b = try await f.service.arrivalAcquire(roots: [f.two], ownerId: UUID())
    await f.service.arrivalRelease(a)
    XCTAssertEqual(Set(f.events.activeRoots), Set([f.two.path, f.three.path]))
    await f.service.arrivalRelease(b)
    XCTAssertEqual(f.events.activeRoots, [f.three.path])
    await f.service.removeOwner(f.ui.ownerID)
    try f.close()
  }

  func testUnknownTokenCannotObserveOrReleaseAnExistingLease() async throws {
    let f = try Fixture()
    let token = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    let wrong = UUID()
    do {
      _ = try await f.service.observeGit(arrivalToken: wrong) { _, _ in XCTFail("Wrong observation ownership") }
      XCTFail("An arbitrary account/receipt UUID must not acquire observation ownership")
    } catch {}
    await f.service.arrivalRelease(wrong)
    XCTAssertEqual(f.events.activeCount, 1)
    await f.service.arrivalRelease(token)
    try f.close()
  }

  func testOldTokenAndLateEventCannotDropOrNotifyReplacementWatch() async throws {
    let f = try Fixture()
    let old = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    let staleEvent = try f.events.callback(f.one.path)
    await f.service.arrivalRelease(old)
    let new = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    let unexpected = expectation(description: "Old stream event must not reach replacement")
    unexpected.isInverted = true
    let observer = try await f.service.observeGit(arrivalToken: new) { _, _ in unexpected.fulfill() }
    await f.service.arrivalRelease(old)
    staleEvent()
    await fulfillment(of: [unexpected], timeout: 0.6)
    XCTAssertEqual(f.events.activeCount, 1)
    await f.service.removeObserver(observer)
    let live = expectation(description: "Replacement stream still delivers")
    _ = try await f.service.observeGit(arrivalToken: new) { _, _ in live.fulfill() }
    try f.events.emit(f.one.path)
    await fulfillment(of: [live], timeout: 2)
    await f.service.arrivalRelease(new)
    try f.close()
  }

  func testReleaseCancelsAndDrainsAlreadyEnteredCallback() async throws {
    let f = try Fixture()
    let token = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    let entered = expectation(description: "Callback entered")
    let gate = Gate()
    let cancelled = ValueBox(false)
    let cancelling = expectation(description: "Release cancelled its exact callback")
    _ = try await f.service.observeGit(arrivalToken: token) { _, _ in
      entered.fulfill()
      await withTaskCancellationHandler { await gate.wait() } onCancel: { cancelling.fulfill() }
      cancelled.withLock { $0 = Task.isCancelled }
    }
    try f.events.emit(f.one.path)
    await fulfillment(of: [entered], timeout: 2)
    let finished = ValueBox(false)
    let release = Task { await f.service.arrivalRelease(token); finished.withLock { $0 = true } }
    await fulfillment(of: [cancelling], timeout: 2)
    do {
      _ = try await f.service.observeGit(arrivalToken: token) { _, _ in }
      XCTFail("Closing token must refuse new callbacks")
    } catch {}
    XCTAssertFalse(finished.withLock { $0 })
    await gate.open()
    await release.value
    XCTAssertTrue(cancelled.withLock { $0 })
    XCTAssertTrue(finished.withLock { $0 })
    XCTAssertEqual(f.events.activeCount, 0)
    try f.close()
  }

  func testConcurrentReleasesBothWaitForTheSameCallbackDrain() async throws {
    let f = try Fixture()
    let token = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    let entered = expectation(description: "Callback entered")
    let gate = Gate()
    let cancelling = expectation(description: "Release entered callback cancellation")
    let secondIssued = expectation(description: "Second release issued")
    let finished = ValueBox(0)
    _ = try await f.service.observeGit(arrivalToken: token) { _, _ in
      entered.fulfill()
      await withTaskCancellationHandler { await gate.wait() } onCancel: { cancelling.fulfill() }
    }
    try f.events.emit(f.one.path)
    await fulfillment(of: [entered], timeout: 2)
    let first = Task { await f.service.arrivalRelease(token); finished.withLock { $0 += 1 } }
    await fulfillment(of: [cancelling], timeout: 2)
    let second = Task {
      secondIssued.fulfill()
      await f.service.arrivalRelease(token)
      finished.withLock { $0 += 1 }
    }
    await fulfillment(of: [secondIssued], timeout: 2)
    XCTAssertEqual(finished.withLock { $0 }, 0)
    await gate.open()
    await first.value
    await second.value
    XCTAssertEqual(finished.withLock { $0 }, 2)
    XCTAssertEqual(f.events.stoppedRoots, [f.one.path])
    try f.close()
  }

  func testContentInvalidationDeliversEvenWhenGitStatusIsUnchanged() async throws {
    let f = try Fixture()
    let token = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    let changed = expectation(description: "File bytes can change without a porcelain change")
    _ = try await f.service.observeGit(arrivalToken: token) { root, _ in
      XCTAssertEqual(root, f.one.path)
      changed.fulfill()
    }
    try f.events.emit(f.one.path)
    await fulfillment(of: [changed], timeout: 2)
    await f.service.arrivalRelease(token)
    try f.close()
  }

  func testObserverCannotReceiveUnacquiredUIRoots() async throws {
    let f = try Fixture()
    _ = try await f.service.watchGit(cwd: f.two.path, context: f.ui)
    let token = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    let unexpected = expectation(description: "UI roots are outside this token")
    unexpected.isInverted = true
    _ = try await f.service.observeGit(arrivalToken: token) { _, _ in unexpected.fulfill() }
    try f.events.emit(f.two.path)
    await fulfillment(of: [unexpected], timeout: 0.6)
    await f.service.arrivalRelease(token)
    await f.service.removeOwner(f.ui.ownerID)
    try f.close()
  }

  func testCurrentReadGrantRevocationPreventsDeliveryEvenWhenUIStillReads() async throws {
    let f = try Fixture()
    _ = try await f.service.watchGit(cwd: f.one.path, context: f.ui)
    let token = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    let unexpected = expectation(description: "A UI status must not bypass Arrival authorization")
    unexpected.isInverted = true
    _ = try await f.service.observeGit(arrivalToken: token) { _, _ in unexpected.fulfill() }
    f.scopes.denyArrival = true
    try f.events.emit(f.one.path)
    await fulfillment(of: [unexpected], timeout: 0.6)
    await f.service.arrivalRelease(token)
    XCTAssertEqual(f.events.activeCount, 1)
    await f.service.removeOwner(f.ui.ownerID)
    try f.close()
  }

  func testCancelledAcquisitionRollsBackAndDrainsPartialInitialization() async throws {
    let f = try Fixture()
    let entered = expectation(description: "Second root status in flight")
    let gate = Gate()
    await f.git.pauseNextTop(root: f.two.path, gate: gate, entered: entered)
    let acquisition = Task { try await f.service.arrivalAcquire(roots: [f.one, f.two], ownerId: UUID()) }
    await fulfillment(of: [entered], timeout: 2)
    acquisition.cancel()
    await gate.open()
    do { _ = try await acquisition.value; XCTFail("Cancelled acquisition cannot hand out a token") } catch {}
    let count = await f.service.count
    XCTAssertEqual(count, 0)
    XCTAssertEqual(f.events.activeCount, 0)
    try f.close()
  }

  func testCancelledBeforeAcquisitionNeverOpensAStream() async throws {
    let f = try Fixture()
    let task = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
    }
    do { _ = try await task.value; XCTFail("Must reject cancelled attachment") } catch {}
    XCTAssertEqual(f.events.starts, 0)
    let calls = await f.git.calls
    XCTAssertEqual(calls, 0)
    try f.close()
  }

  func testNonFileURLIsRejectedAndEarlierRootIsRolledBack() async throws {
    let f = try Fixture()
    do {
      _ = try await f.service.arrivalAcquire(roots: [f.one, XCTUnwrap(URL(string: "https://example.test/repo"))], ownerId: UUID())
      XCTFail("Remote URL is not a local observation root")
    } catch {}
    XCTAssertEqual(f.events.activeCount, 0)
    try f.close()
  }

  func testAccountAndAttachmentRevocationAreRecheckedInsideCallbackFinalCommit() async throws {
    // Two expanded cases, one per actual final writer fence.
    for revokeAccount in [true, false] {
      let f = try Fixture()
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let authority = BackendArrivalW2Code.Authority(account: account, attachment: attachment)
      let entered = expectation(description: "Observation callback suspended before commit")
      let gate = Gate()
      let committed = ValueBox(false)
      let attempted = expectation(description: "Actual final writer was checked")
      let token = try await f.service.arrivalAcquire(roots: [f.one], ownerId: UUID())
      _ = try await f.service.observeGit(arrivalToken: token) { _, _ in
        entered.fulfill()
        await gate.wait()
        do { try authority.withMutation { committed.withLock { $0 = true } } } catch {}
        attempted.fulfill()
      }
      try f.events.emit(f.one.path)
      await fulfillment(of: [entered], timeout: 2)
      if revokeAccount { account.invalidate() } else { attachment.invalidate() }
      await gate.open()
      await fulfillment(of: [attempted], timeout: 2)
      await f.service.arrivalRelease(token)
      XCTAssertFalse(committed.withLock { $0 })
      try f.close()
    }
  }

  func testDisabledOrLegacyFactoryIsInert() async throws {
    let f = try await ArrivalB10CompositionTests.Fixture(enabled: false)
    let owners = try await NativeArrivalB2Code.make(f.context)
    XCTAssertNil(owners)
    try await f.close()
  }

  func testFreeFactoryDoesNotAcquireWatches() async throws {
    let f = try await ArrivalB10CompositionTests.Fixture(entitled: false)
    let owners = try await NativeArrivalB2Code.make(f.context)
    XCTAssertNil(owners)
    try await f.close()
  }

  func testAbsentNativeOwnerIsUnavailableRatherThanEmptyComplete() async throws {
    let f = try await ArrivalB10CompositionTests.Fixture(hasOwners: false)
    do { _ = try await NativeArrivalB2Code.make(f.context); XCTFail("Missing native owner") } catch {}
    try await f.close()
  }

  func testBinRefusalOccursBeforeOwnerOrHistoryAccess() async throws {
    let touched = ValueBox(0)
    let owner = BackendArrivalW8Delete(deviceId: UUID().uuidString, lifetime: .init(), ports: .init(
      check: { touched.withLock { $0 += 1 } }, syncEnabled: { _ in XCTFail("Bin scope reached choices"); return false },
      mark: { _, _ in XCTFail("Bin scope reached marks"); return nil },
      target: { _ in XCTFail("Bin scope reached targets"); return nil },
      owners: { touched.withLock { $0 += 1 }; return [:] },
      manuals: { touched.withLock { $0 += 1 }; return [] },
      history: { _, _ in touched.withLock { $0 += 1 }; throw ArrivalFailure.unavailable },
      publish: { _, _ in XCTFail("No publication for Bin read"); throw ArrivalFailure.unavailable },
      sourceChanged: { _ in XCTFail("No source mutation for Bin read") }, macName: { $0 }))
    do { _ = try await owner.contents(allowBin: false); XCTFail("AI has no Bin access") } catch {}
    do { _ = try await owner.retainedGroups(projectId: nil, allowBin: false); XCTFail("AI has no Bin history") } catch {}
    XCTAssertEqual(touched.withLock { $0 }, 0)
  }

  private final class ValueBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
      try lock.withLock { try body(&value) }
    }
  }

  private struct Fixture: Sendable {
    let base: URL
    let one: URL
    let two: URL
    let three: URL
    let scopes: Scopes
    let git: GitPort
    let events: Events
    let service: BackendFileWatchService
    let ui = NativeRPCContext(caller: .nativeApp, ownerID: "synthetic-ui")
    init() throws {
      base = try BackendFilesystemAuthority.canonical(FileManager.default.temporaryDirectory)
        .appendingPathComponent("arrival-g16-" + UUID().uuidString)
      one = base.appendingPathComponent("one")
      two = base.appendingPathComponent("two")
      three = base.appendingPathComponent("three")
      for root in [one, two, three] {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
      }
      let scopes = Scopes(root: base)
      self.scopes = scopes
      let authority = BackendFilesystemAuthority { context in try scopes.read(context) }
      let git = GitPort()
      self.git = git
      let events = Events()
      self.events = events
      service = BackendFileWatchService(files: BackendFilesystemService(authority: authority),
        git: BackendGitService(authority: authority, runner: git,
          bounds: .init(homes: [], base: nil, madeByApp: { _ in false })), registry: NativeChannelRegistry(),
        streamFactory: { roots, event in try events.start(roots, event: event) })
    }
    func close() throws {
      XCTAssertEqual(events.activeCount, 0, "Every test must release its own subscriptions")
      try FileManager.default.removeItem(at: base)
    }
  }

  private final class Scopes: Sendable {
    struct State { var contexts: [NativeRPCContext] = []; var denyArrival = false }
    let root: URL
    let state = ValueBox(State())
    init(root: URL) { self.root = root }
    var contexts: [NativeRPCContext] { state.withLock { $0.contexts } }
    var denyArrival: Bool {
      get { state.withLock { $0.denyArrival } }
      set { state.withLock { $0.denyArrival = newValue } }
    }
    func read(_ context: NativeRPCContext) throws -> BackendFilesystemScope {
      try state.withLock {
        $0.contexts.append(context)
        if $0.denyArrival && context.caller == .internalEngine { throw ArrivalFailure.unavailable }
        return BackendFilesystemScope(readRoots: [root])
      }
    }
  }

  private actor Gate {
    var isOpen = false
    var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
      if isOpen { return }
      await withCheckedContinuation { waiting.append($0) }
    }
    func open() {
      isOpen = true
      let all = waiting
      waiting.removeAll()
      for continuation in all { continuation.resume() }
    }
  }

  private actor GitPort: BackendGitExecuting {
    enum Mode { case repository, missing, plainFolder, incompleteMetadata }
    var mode = Mode.repository
    var calls = 0
    var pause: (root: String, gate: Gate, entered: XCTestExpectation)?
    func setMode(_ mode: Mode) { self.mode = mode }
    func pauseNextTop(root: String, gate: Gate, entered: XCTestExpectation) { pause = (root, gate, entered) }
    func run(cwd: String, arguments: [String], context: NativeRPCContext, writing: Bool,
      timeoutMilliseconds: Int, maximumBytes: Int) async throws -> BackendGitOutcome {
      calls += 1
      XCTAssertFalse(writing, "An observation lease must never write through Git")
      if arguments == ["rev-parse", "--show-toplevel"], let paused = pause, paused.root == cwd {
        pause = nil
        paused.entered.fulfill()
        await paused.gate.wait()
      }
      switch mode {
      case .missing: return .init(ok: false, stdout: "", stderr: "synthetic missing Git", missing: true, exitCode: 127, timedOut: false)
      case .plainFolder: return .init(ok: false, stdout: "", stderr: "fatal: not a git repository", missing: false, exitCode: 128, timedOut: false)
      case .incompleteMetadata:
        if arguments.contains("--git-common-dir") {
          return .init(ok: false, stdout: "", stderr: "synthetic common directory failure", missing: false, exitCode: 128, timedOut: false)
        }
      case .repository: break
      }
      let output: String
      switch arguments {
      case ["rev-parse", "--show-toplevel"]: output = cwd + "\n"
      case ["rev-parse", "--show-toplevel", "--absolute-git-dir"]: output = cwd + "\n" + cwd + "/.git\n"
      case ["rev-parse", "--path-format=absolute", "--git-common-dir"]: output = cwd + "/.git\n"
      case ["rev-parse", "--path-format=absolute", "--absolute-git-dir", "--git-common-dir"]:
        output = cwd + "/.git\n" + cwd + "/.git\n"
      case ["status", "--porcelain=v2", "--branch", "-z"]: output = "# branch.head main\0# branch.oid synthetic\0"
      default: output = ""
      }
      return .init(ok: true, stdout: output, stderr: "", missing: false, exitCode: 0, timedOut: false)
    }
  }

  private final class Events: Sendable {
    struct Subscription: Sendable { let root: String; let callback: @Sendable () -> Void }
    struct State {
      var active: [UUID: Subscription] = [:]
      var starts = 0
      var stopped: [String] = []
      var failRoot: String?
    }
    let state = ValueBox(State())
    var starts: Int { state.withLock { $0.starts } }
    var activeCount: Int { state.withLock { $0.active.count } }
    var activeRoots: [String] { state.withLock { $0.active.values.map(\.root).sorted() } }
    var stoppedRoots: [String] { state.withLock { $0.stopped } }
    var failRoot: String? {
      get { state.withLock { $0.failRoot } }
      set { state.withLock { $0.failRoot = newValue } }
    }
    func start(_ paths: [String], event: @escaping @Sendable () -> Void) throws -> @Sendable () -> Void {
      let root = try XCTUnwrap(paths.first)
      let id = UUID()
      try state.withLock {
        if root == $0.failRoot { throw ArrivalFailure.unavailable }
        $0.starts += 1
        $0.active[id] = Subscription(root: root, callback: event)
      }
      return { [self] in
        state.withLock {
          if let old = $0.active.removeValue(forKey: id) { $0.stopped.append(old.root) }
        }
      }
    }
    func callback(_ root: String) throws -> @Sendable () -> Void {
      try state.withLock { try XCTUnwrap($0.active.values.first { $0.root == root }?.callback) }
    }
    func emit(_ root: String) throws { try callback(root)() }
  }
}
