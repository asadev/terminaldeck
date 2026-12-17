import CryptoKit
import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
@testable import TerminalDeckNativeCore

/// New adapter cases only. The reused fixtures contain synthetic account/crypto/native ports;
/// no fixture is a production supplier and no test accesses a real Keychain, provider or app.
@Suite("ArrivalG43Tests", .serialized)
@MainActor
final class ArrivalG43Tests {
  private enum Failure: Error, Equatable { case denied, incomplete }

  private final class Trace: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func add(_ value: String) { lock.withLock { values.append(value) } }
    var events: [String] { lock.withLock { values } }
  }

  private actor WatchPorts {
    let trace: Trace
    private var observers: [UUID: @Sendable (String, NativeRPCValue) async -> Void] = [:]
    private var leases: [UUID: UUID] = [:]
    var failAcquisition = false
    var afterAcquisition: (@Sendable () -> Void)?
    init(_ trace: Trace) { self.trace = trace }
    func configure(fail: Bool = false, after: (@Sendable () -> Void)? = nil) {
      failAcquisition = fail
      afterAcquisition = after
    }
    func subscribe(_ callback: @escaping @Sendable (String, NativeRPCValue) async -> Void) -> UUID {
      let id = UUID()
      observers[id] = callback
      trace.add("subscribe")
      return id
    }
    func unsubscribe(_ id: UUID) {
      if observers.removeValue(forKey: id) != nil { trace.add("unsubscribe") }
    }
    func acquire(_ roots: [URL], _ owner: UUID) throws -> UUID {
      trace.add("acquire")
      if failAcquisition { throw Failure.denied }
      let id = UUID()
      leases[id] = owner
      afterAcquisition?()
      return id
    }
    func release(_ id: UUID) {
      if leases.removeValue(forKey: id) != nil { trace.add("release") }
    }
    func emit(_ path: String) async {
      for observer in observers.values { await observer(path, .null) }
    }
    var leaseCount: Int { leases.count }
    var observerCount: Int { observers.count }
  }

  private nonisolated func watch(_ ports: WatchPorts, lifetime: CloudArrivalWriteLifetime,
    roots: [URL] = [URL(fileURLWithPath: "/synthetic/registered")]) async throws -> BackendArrivalW2Code.Observation {
    try await NativeArrivalB2Code.observe(roots: roots, lifetime: lifetime, check: { try lifetime.check() },
      acquire: { try await ports.acquire($0, $1) }, release: { await ports.release($0) },
      subscribe: { await ports.subscribe($0) }, unsubscribe: { await ports.unsubscribe($0) })
  }

  private actor RootCut {
    private var roots: [URL]
    private var unavailable = false
    init(_ roots: [URL]) { self.roots = roots }
    func set(_ roots: [URL], unavailable: Bool = false) {
      self.roots = roots
      self.unavailable = unavailable
    }
    func read() throws -> [URL] {
      if unavailable { throw Failure.incomplete }
      return roots
    }
  }

  @Test func registryRootChangeRenewsOnlyThisAccountsRealWatchLease() async throws {
    let trace = Trace()
    let ports = WatchPorts(trace)
    let account = CloudArrivalWriteLifetime()
    let registry = NativeChannelRegistry()
    let first = URL(fileURLWithPath: "/synthetic/first")
    let second = URL(fileURLWithPath: "/synthetic/second")
    let cut = RootCut([first])
    let owner = NativeArrivalB2Code.RepositoryObservation(check: { try account.check() },
      roots: { try await cut.read() }, observe: { [self] roots in try await watch(ports, lifetime: account, roots: roots) })
    let observation = try await owner.start { changed in
      try await registry.subscribe("project-registry:changed", ownerID: "g43-root-watch") { _ in try await changed() }
    }
    var events = observation.events.makeAsyncIterator()
    await cut.set([second])
    try await registry.publish("project-registry:changed", arguments: [])
    let nextEvent1 = await events.next()
    #expect(nextEvent1 != nil)
    #expect(await ports.leaseCount == 1)
    #expect(trace.events.filter { $0 == "acquire" }.count == 2)
    #expect(trace.events.filter { $0 == "release" }.count == 1)
    await ports.emit(second.path)
    let nextEvent2 = await events.next()
    #expect(nextEvent2 != nil)
    await observation.cancel()
    #expect(await ports.leaseCount == 0)
  }

  @Test func failedRegistryCutPreservesTheLastOwnedWatchesAndSignalsFailure() async throws {
    let ports = WatchPorts(Trace())
    let registry = NativeChannelRegistry()
    let account = CloudArrivalWriteLifetime()
    let cut = RootCut([URL(fileURLWithPath: "/synthetic/first")])
    let owner = NativeArrivalB2Code.RepositoryObservation(check: { try account.check() },
      roots: { try await cut.read() }, observe: { [self] roots in try await watch(ports, lifetime: account, roots: roots) })
    let observation = try await owner.start { changed in
      try await registry.subscribe("project-registry:changed", ownerID: "g43-failed-cut") { _ in try await changed() }
    }
    var events = observation.events.makeAsyncIterator()
    await cut.set([], unavailable: true)
    try await registry.publish("project-registry:changed", arguments: [])
    let nextEvent3 = await events.next()
    #expect(nextEvent3 != nil)
    #expect(await ports.leaseCount == 1)
    #expect(await ports.observerCount == 1)
    await observation.cancel()
    #expect(await ports.leaseCount == 0)
  }

  @Test func rootWatchStopWaitsForItsInFlightAcquisitionToDrain() async throws {
    let trace = Trace()
    let ports = WatchPorts(trace)
    let registry = NativeChannelRegistry()
    let account = CloudArrivalWriteLifetime()
    let first = URL(fileURLWithPath: "/synthetic/first")
    let second = URL(fileURLWithPath: "/synthetic/second")
    let cut = RootCut([first])
    let acquisition = Pause()
    let unsubscribed = Pause()
    let owner = NativeArrivalB2Code.RepositoryObservation(check: { try account.check() },
      roots: { try await cut.read() }, observe: { [self] roots in
        if roots == [second] { await acquisition.wait() }
        return try await watch(ports, lifetime: account, roots: roots)
      })
    let observation = try await owner.start { changed in
      let subscription = try await registry.subscribe("project-registry:changed", ownerID: "g43-drain") { _ in try await changed() }
      return NativeRPCSubscription(cancel: {
        await subscription.cancelAndWait()
        await unsubscribed.release()
      })
    }
    await cut.set([second])
    let publishing = Task { try await registry.publish("project-registry:changed", arguments: []) }
    await acquisition.waitUntilEntered()
    let stopping = Task {
      await observation.cancel()
      trace.add("stopped")
    }
    await unsubscribed.wait()
    #expect(!trace.events.contains("stopped"))
    await acquisition.release()
    try await publishing.value
    await stopping.value
    #expect(trace.events.last == "stopped")
    #expect(await ports.leaseCount == 0)
    #expect(await ports.observerCount == 0)
    try account.check()
  }

  private func authority(_ lifetime: CloudArrivalWriteLifetime = CloudArrivalWriteLifetime()) -> BackendArrivalW4AI.Authority {
    .init(subject: "g43-synthetic-account", deviceId: "10000000-0000-4000-8000-000000000043",
      lifetime: lifetime, check: {})
  }

  private nonisolated func subscription(_ name: String, trace: Trace) -> BackendArrivalW4AI.Observation {
    let stream = AsyncStream<BackendArrivalW4AI.Event>.makeStream()
    trace.add("acquired:" + name)
    return .init(events: stream.stream, cancel: {
      trace.add("cancelled:" + name)
      stream.continuation.finish()
    })
  }

  @Test func codeWatchAcquiresOnlyItsLeaseAndFiltersUnownedRoots() async throws {
    let trace = Trace()
    let ports = WatchPorts(trace)
    let observation = try await watch(ports, lifetime: CloudArrivalWriteLifetime())
    await ports.emit("/synthetic/registered-other/file")
    await ports.emit("/synthetic/registered/nested")
    var events = observation.events.makeAsyncIterator()
    let event = await events.next()
    #expect(event != nil)
    await observation.cancel()
    #expect(await ports.leaseCount == 0)
    #expect(await ports.observerCount == 0)
    #expect(trace.events == ["subscribe", "acquire", "unsubscribe", "release"])
  }

  @Test func failedCodeWatchAcquisitionRemovesOnlyItsObserver() async throws {
    let trace = Trace()
    let ports = WatchPorts(trace)
    let retained = try await watch(ports, lifetime: CloudArrivalWriteLifetime())
    await ports.configure(fail: true)
    await #expect(throws: Failure.denied) { _ = try await self.watch(ports, lifetime: CloudArrivalWriteLifetime()) }
    #expect(await ports.observerCount == 1)
    #expect(await ports.leaseCount == 1)
    await retained.cancel()
    #expect(await ports.leaseCount == 0)
  }

  @Test func cancellationAfterCodeAcquisitionReleasesTheExactToken() async throws {
    let trace = Trace()
    let ports = WatchPorts(trace)
    let lifetime = CloudArrivalWriteLifetime()
    await ports.configure(after: { lifetime.invalidate() })
    await #expect(throws: CancellationError.self) { _ = try await self.watch(ports, lifetime: lifetime) }
    #expect(trace.events == ["subscribe", "acquire", "unsubscribe", "release"])
    #expect(await ports.leaseCount == 0)
    #expect(await ports.observerCount == 0)
  }

  @Test func stoppedCodeAccountCannotDetachTheNewAccountsWatch() async throws {
    let trace = Trace()
    let ports = WatchPorts(trace)
    let oldLifetime = CloudArrivalWriteLifetime()
    let old = try await watch(ports, lifetime: oldLifetime)
    let current = try await watch(ports, lifetime: CloudArrivalWriteLifetime())
    oldLifetime.invalidate()
    await old.cancel()
    await old.cancel()
    #expect(await ports.leaseCount == 1)
    #expect(await ports.observerCount == 1)
    await ports.emit("/synthetic/registered")
    var events = current.events.makeAsyncIterator()
    let nextEvent4 = await events.next()
    #expect(nextEvent4 != nil)
    await current.cancel()
    #expect(trace.events.filter { $0 == "release" }.count == 2)
  }

  @Test func cancelledCodeAccountFinishesWithoutDeliveringAnotherEvent() async throws {
    let ports = WatchPorts(Trace())
    let lifetime = CloudArrivalWriteLifetime()
    let observation = try await watch(ports, lifetime: lifetime)
    lifetime.invalidate()
    await ports.emit("/synthetic/registered")
    var events = observation.events.makeAsyncIterator()
    let nextEvent5 = await events.next()
    #expect(nextEvent5 == nil)
    await observation.cancel()
  }

  @Test func noCodeRootsRemainARealEmptyWatchCut() async throws {
    let ports = WatchPorts(Trace())
    let observation = try await watch(ports, lifetime: CloudArrivalWriteLifetime(), roots: [])
    #expect(await ports.leaseCount == 1)
    await observation.cancel()
    #expect(await ports.leaseCount == 0)
  }

  @Test(arguments: [0, 1, 2, 3, 4])
  func failedAISubscriptionUnwindsExactlyTheAcquiredPrefix(failing: Int) async throws {
    let trace = Trace()
    let suppliers: [@Sendable () async throws -> BackendArrivalW4AI.Observation] = (0..<4).map { index in
      { [self] in
        if index == failing { throw Failure.incomplete }
        return subscription(String(index), trace: trace)
      }
    }
    if failing == 4 {
      let observation = try await NativeArrivalB5AI.observe(check: {}, acquire: suppliers, stopped: { trace.add("stopped") })
      await observation.cancel()
      #expect(trace.events.filter { $0.hasPrefix("cancelled:") }.count == 4)
    } else {
      await #expect(throws: Failure.incomplete) {
        _ = try await NativeArrivalB5AI.observe(check: {}, acquire: suppliers, stopped: { trace.add("stopped") })
      }
      let expected = (0..<failing).map { "acquired:" + String($0) }
        + (0..<failing).reversed().map { "cancelled:" + String($0) } + ["stopped"]
      #expect(trace.events == expected)
    }
  }

  @Test(arguments: [0, 1, 2, 3])
  func AIAccountRevocationAfterEachSubscriptionDrainsItsStages(revokedAfter: Int) async throws {
    let trace = Trace()
    let lifetime = CloudArrivalWriteLifetime()
    let suppliers: [@Sendable () async throws -> BackendArrivalW4AI.Observation] = (0..<4).map { index in
      { [self] in
        let result = subscription(String(index), trace: trace)
        if index == revokedAfter { lifetime.invalidate() }
        return result
      }
    }
    await #expect(throws: CancellationError.self) {
      _ = try await NativeArrivalB5AI.observe(check: { try lifetime.check() }, acquire: suppliers,
        stopped: { trace.add("stopped") })
    }
    #expect(trace.events.filter { $0.hasPrefix("cancelled:") }.count == revokedAfter + 1)
    #expect(trace.events.last == "stopped")
  }

  @Test func oldAIObservationStopIsIdempotentAndLeavesNewAccountAlone() async throws {
    let trace = Trace()
    let old = try await NativeArrivalB5AI.observe(check: {}, acquire: [
      { [self] in subscription("old", trace: trace) }
    ], stopped: { trace.add("old-stopped") })
    let current = try await NativeArrivalB5AI.observe(check: {}, acquire: [
      { [self] in subscription("current", trace: trace) }
    ], stopped: { trace.add("current-stopped") })
    async let first: Void = old.cancel()
    async let second: Void = old.cancel()
    _ = await (first, second)
    #expect(trace.events.filter { $0 == "cancelled:old" }.count == 1)
    #expect(!trace.events.contains("cancelled:current"))
    await current.cancel()
    #expect(trace.events.filter { $0 == "current-stopped" }.count == 1)
  }

  @Test func unavailableAIAccountAcquiresNoSubscription() async throws {
    let trace = Trace()
    await #expect(throws: Failure.denied) {
      _ = try await NativeArrivalB5AI.observe(check: { throw Failure.denied }, acquire: [
        { [self] in subscription("unreachable", trace: trace) }
      ], stopped: { trace.add("stopped") })
    }
    #expect(trace.events == ["stopped"])
  }

  @Test(arguments: ["off", "legacy", "free", "no-owner"])
  func factoriesRefuseBeforeContentKeysBrowserOrInstallerIO(mode: String) async throws {
    let fixture = try await ArrivalB10CompositionTests.Fixture(enabled: mode != "off" && mode != "legacy",
      entitled: mode != "free", hasOwners: mode != "no-owner")
    let secrets = try await B3Fixture.make()
    do {
      let before = try FileManager.default.subpathsOfDirectory(atPath: fixture.directory.path).sorted()
      let originalKeyOwners = await secrets.outbox.registrations
      let originalKeyFiles = try FileManager.default.subpathsOfDirectory(atPath: secrets.directory.path).sorted()
      let context = fixture.context
      let ai = BackendArrivalW4AI.Authority(subject: context.shared.subject, deviceId: context.shared.device.deviceId,
        lifetime: context.shared.lifetime, check: { throw Failure.denied })
      await #expect(throws: (any Error).self) { _ = try await NativeArrivalB5AI.make(context, authority: ai) }
      await #expect(throws: (any Error).self) { _ = try await NativeArrivalB4Signing.make(context, secrets: secrets.access) }
      if mode == "no-owner" {
        await #expect(throws: (any Error).self) { _ = try await NativeArrivalB2Code.make(context) }
      } else {
        let result = try await NativeArrivalB2Code.make(context)
        #expect(result == nil)
      }
      #expect(fixture.production.arrivalB5InstallerOwner == nil)
      #expect(await secrets.outbox.registrations == originalKeyOwners)
      #expect(try FileManager.default.subpathsOfDirectory(atPath: secrets.directory.path).sorted() == originalKeyFiles)
      #expect(try FileManager.default.subpathsOfDirectory(atPath: fixture.directory.path).sorted() == before)
    } catch {
      try await fixture.close()
      try secrets.cleanup()
      throw error
    }
    try await fixture.close()
    try secrets.cleanup()
  }

  @Test(arguments: ["subject", "lifetime"])
  func AIFactoryRejectsMismatchedAuthorityBeforePreparedContent(mismatch: String) async throws {
    let fixture = try await ArrivalB10CompositionTests.Fixture()
    do {
      let context = fixture.context
      let ai = BackendArrivalW4AI.Authority(subject: mismatch == "subject" ? "other-account" : context.shared.subject,
        deviceId: context.shared.device.deviceId,
        lifetime: mismatch == "lifetime" ? CloudArrivalWriteLifetime() : context.shared.lifetime,
        check: { throw Failure.denied })
      await #expect(throws: BackendArrivalW4AI.Failure.ownerBindingUnavailable) {
        _ = try await NativeArrivalB5AI.make(context, authority: ai)
      }
    } catch {
      try await fixture.close()
      throw error
    }
    try await fixture.close()
  }

  private func request(tool: String = "codex", destination: BackendArrivalPrograms.Destination? = nil,
    operation: UUID = UUID(), version: String = "1.2.3") -> BackendArrivalPrograms.Request {
    let manifest = BackendArrivalPrograms.Manifest(toolId: tool, source: .vendor, package: tool,
      version: version, executableNames: [tool])
    return .init(operationId: operation, manifest: manifest,
      package: .init(source: .vendor, package: tool, version: version,
        sha256: String(repeating: "a", count: 64), artifactId: "synthetic-verified-artifact"),
      platform: "macos-arm64", destination: destination ?? .appOwned(URL(fileURLWithPath: "/synthetic/tools/" + tool)))
  }

  private nonisolated func observed(_ request: BackendArrivalPrograms.Request) -> BackendArrivalPrograms.Observation {
    let root: URL
    switch request.destination {
    case .appOwned(let directory): root = directory
    case .helper: root = URL(fileURLWithPath: "/synthetic/helpers")
    }
    return .init(version: request.package.version, packageSHA256: request.package.sha256,
      executableName: request.manifest.toolId, executable: root.appendingPathComponent(request.manifest.toolId),
      packageVerified: true, executableVerified: true)
  }

  private func baseInstall(authorize: @escaping @Sendable (BackendArrivalPrograms.Request, NativeRPCContext?) async throws -> Bool = { _, _ in true })
    -> BackendCloudToolsInstallers.Arrival {
    .init(disposition: { _ in .required }, resolveOfficial: { _, _ in throw Failure.denied },
      observe: { _ in nil }, authorize: authorize, osConsent: { _ in .satisfied },
      stageVerified: { request in .init(reference: "synthetic-stage", sha256: request.package.sha256) },
      codingAI: { _, _ in throw Failure.denied }, helper: { _, _ in throw Failure.denied }, changed: { _ in })
  }

  @Test(arguments: [false, true])
  func exactInstallReceivesOriginalApprovedRPCAndConsumesItOnce(helper: Bool) async throws {
    let trace = Trace()
    let ai = authority()
    let binding = NativeArrivalB5AI.InstallBinding(authority: ai)
    let rpc = NativeRPCContext(caller: .pairedDevice, ownerID: "g43-approved-caller", capabilities: ["install"])
    let input = request(tool: helper ? "g43-helper" : "codex", destination: helper ? .helper : nil)
    let execute: NativeArrivalB5AI.InstallBinding.Execute = { [self] request, _, passed in
      #expect(passed?.requestID == rpc.requestID)
      #expect(passed?.ownerID == rpc.ownerID)
      #expect(passed?.capabilities == rpc.capabilities)
      trace.add("executed")
      return observed(request)
    }
    let ports = binding.ports(baseInstall(), codingAI: execute, helper: execute)
    #expect(try await ports.authorize(input, rpc))
    let artifact = try await ports.stageVerified(input)
    let install = helper ? ports.helper : ports.codingAI
    #expect(try await install(input, artifact) == .completed)
    await #expect(throws: BackendArrivalW4AI.Failure.ownerBindingUnavailable) { _ = try await install(input, artifact) }
    #expect(trace.events == ["executed"])
    await binding.stop()
  }

  @Test func lifecycleInstallRetainsExplicitNilRPCOnlyAfterOwnerAuthorization() async throws {
    let trace = Trace()
    let binding = NativeArrivalB5AI.InstallBinding(authority: authority())
    let input = request()
    let ports = binding.ports(baseInstall(authorize: { _, rpc in
      #expect(rpc == nil)
      trace.add("authorized-lifecycle")
      return true
    }), codingAI: { [self] request, _, rpc in
      #expect(rpc == nil)
      trace.add("executed-lifecycle")
      return observed(request)
    }, helper: { _, _, _ in throw Failure.denied })
    let artifact = try await ports.stageVerified(input)
    await #expect(throws: BackendArrivalW4AI.Failure.ownerBindingUnavailable) { _ = try await ports.codingAI(input, artifact) }
    #expect(try await ports.authorize(input, nil))
    #expect(try await ports.codingAI(input, artifact) == .completed)
    #expect(trace.events == ["authorized-lifecycle", "executed-lifecycle"])
    await binding.stop()
  }

  @Test func deniedInstallerApprovalNeverReachesTheExactExecutionSupplier() async throws {
    let trace = Trace()
    let binding = NativeArrivalB5AI.InstallBinding(authority: authority())
    let input = request()
    let ports = binding.ports(baseInstall(authorize: { _, _ in false }), codingAI: { [self] request, _, _ in
      trace.add("unexpected-execution")
      return observed(request)
    }, helper: { _, _, _ in throw Failure.denied })
    #expect(try await !ports.authorize(input, nil))
    let artifact = try await ports.stageVerified(input)
    await #expect(throws: BackendArrivalW4AI.Failure.ownerBindingUnavailable) { _ = try await ports.codingAI(input, artifact) }
    #expect(trace.events.isEmpty)
    await binding.stop()
  }

  @Test(arguments: ["operation", "version", "destination", "tool"])
  func installCannotBorrowApprovalForAnotherOriginal(change: String) async throws {
    let trace = Trace()
    let binding = NativeArrivalB5AI.InstallBinding(authority: authority())
    let input = request()
    let other = request(tool: change == "tool" ? "claude" : "codex",
      destination: change == "destination" ? .appOwned(URL(fileURLWithPath: "/synthetic/another")) : input.destination,
      operation: change == "operation" ? UUID() : input.operationId,
      version: change == "version" ? "9.9.9" : input.package.version)
    let ports = binding.ports(baseInstall(), codingAI: { [self] request, _, _ in
      trace.add("unexpected-execution")
      return observed(request)
    }, helper: { _, _, _ in throw Failure.denied })
    #expect(try await ports.authorize(input, nil))
    await #expect(throws: BackendArrivalW4AI.Failure.ownerBindingUnavailable) {
      _ = try await ports.codingAI(other, .init(reference: "synthetic-stage", sha256: other.package.sha256))
    }
    #expect(trace.events.isEmpty)
    await binding.stop()
  }

  @Test(arguments: ["digest", "empty-reference"])
  func installRefusesWrongVerifiedArtifactBeforeExecution(change: String) async throws {
    let trace = Trace()
    let binding = NativeArrivalB5AI.InstallBinding(authority: authority())
    let input = request()
    let ports = binding.ports(baseInstall(), codingAI: { [self] request, _, _ in
      trace.add("unexpected-execution")
      return observed(request)
    }, helper: { _, _, _ in throw Failure.denied })
    #expect(try await ports.authorize(input, nil))
    let artifact = BackendArrivalPrograms.Artifact(reference: change == "empty-reference" ? "" : "synthetic-stage",
      sha256: change == "digest" ? String(repeating: "b", count: 64) : input.package.sha256)
    await #expect(throws: BackendArrivalW4AI.Failure.ownerBindingUnavailable) { _ = try await ports.codingAI(input, artifact) }
    #expect(trace.events.isEmpty)
    await binding.stop()
  }

  @Test(arguments: ["account", "attachment"])
  func cancelledInstallCannotReachThePhysicalSupplier(fence: String) async throws {
    let trace = Trace()
    let account = CloudArrivalWriteLifetime()
    let ai = authority(account)
    let binding = NativeArrivalB5AI.InstallBinding(authority: ai)
    let input = request()
    let ports = binding.ports(baseInstall(), codingAI: { [self] request, _, _ in
      trace.add("unexpected-execution")
      return observed(request)
    }, helper: { _, _, _ in throw Failure.denied })
    #expect(try await ports.authorize(input, nil))
    if fence == "account" { account.invalidate() } else { ai.stop() }
    await #expect(throws: CancellationError.self) {
      _ = try await ports.codingAI(input, .init(reference: "synthetic-stage", sha256: input.package.sha256))
    }
    #expect(trace.events.isEmpty)
    await binding.stop()
  }

  @Test(arguments: ["account", "attachment"])
  func realFinalCommitRefusesRevocationInsideTheInstallSupplier(fence: String) async throws {
    let trace = Trace()
    let account = CloudArrivalWriteLifetime()
    let ai = authority(account)
    let binding = NativeArrivalB5AI.InstallBinding(authority: ai)
    let input = request()
    let ports = binding.ports(baseInstall(), codingAI: { [self] request, _, _ in
      if fence == "account" { account.invalidate() } else { ai.stop() }
      try ai.withMutation { trace.add("physical-write") }
      return observed(request)
    }, helper: { _, _, _ in throw Failure.denied })
    #expect(try await ports.authorize(input, nil))
    await #expect(throws: CancellationError.self) {
      _ = try await ports.codingAI(input, .init(reference: "synthetic-stage", sha256: input.package.sha256))
    }
    #expect(trace.events.isEmpty)
    await binding.stop()
  }

  @Test(arguments: ["version", "digest", "name", "destination", "package", "executable"])
  func completedInstallRequiresTheExactPhysicalObservation(change: String) async throws {
    let binding = NativeArrivalB5AI.InstallBinding(authority: authority())
    let input = request()
    let ports = binding.ports(baseInstall(), codingAI: { [self] request, _, _ in
      let real = observed(request)
      return .init(version: change == "version" ? "9.9.9" : real.version,
        packageSHA256: change == "digest" ? String(repeating: "b", count: 64) : real.packageSHA256,
        executableName: change == "name" ? "another-tool" : real.executableName,
        executable: change == "destination" ? URL(fileURLWithPath: "/outside/codex") : real.executable,
        packageVerified: change != "package", executableVerified: change != "executable")
    }, helper: { _, _, _ in throw Failure.denied })
    #expect(try await ports.authorize(input, nil))
    await #expect(throws: BackendArrivalW4AI.Failure.invalidEntry) {
      _ = try await ports.codingAI(input, .init(reference: "synthetic-stage", sha256: input.package.sha256))
    }
    await binding.stop()
  }

  @Test func executionFailureDoesNotAuthorizeAReplayOrStopTheAccount() async throws {
    let account = CloudArrivalWriteLifetime()
    let binding = NativeArrivalB5AI.InstallBinding(authority: authority(account))
    let input = request()
    let ports = binding.ports(baseInstall(), codingAI: { _, _, _ in throw Failure.incomplete },
      helper: { _, _, _ in throw Failure.denied })
    #expect(try await ports.authorize(input, nil))
    let artifact = try await ports.stageVerified(input)
    await #expect(throws: Failure.incomplete) { _ = try await ports.codingAI(input, artifact) }
    await #expect(throws: BackendArrivalW4AI.Failure.ownerBindingUnavailable) { _ = try await ports.codingAI(input, artifact) }
    await binding.stop()
    try account.check()
  }

  @Test func oldInstallBindingStopCannotRemoveTheNewBindingsApproval() async throws {
    let account = CloudArrivalWriteLifetime()
    let old = NativeArrivalB5AI.InstallBinding(authority: authority(account))
    let current = NativeArrivalB5AI.InstallBinding(authority: authority(account))
    let execute: NativeArrivalB5AI.InstallBinding.Execute = { [self] request, _, _ in observed(request) }
    let oldPorts = old.ports(baseInstall(), codingAI: execute, helper: execute)
    let currentPorts = current.ports(baseInstall(), codingAI: execute, helper: execute)
    let input = request()
    #expect(try await oldPorts.authorize(input, nil))
    #expect(try await currentPorts.authorize(input, nil))
    await old.stop()
    let artifact = try await currentPorts.stageVerified(input)
    await #expect(throws: CancellationError.self) { _ = try await oldPorts.codingAI(input, artifact) }
    #expect(try await currentPorts.codingAI(input, artifact) == .completed)
    try account.check()
    await current.stop()
  }

  private actor Pause {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var finish: CheckedContinuation<Void, Never>?
    func wait() async {
      entered = true
      for waiter in entryWaiters { waiter.resume() }
      entryWaiters.removeAll()
      if released { return }
      await withCheckedContinuation { finish = $0 }
    }
    func waitUntilEntered() async {
      if entered { return }
      await withCheckedContinuation { entryWaiters.append($0) }
    }
    func release() {
      released = true
      finish?.resume()
      finish = nil
    }
  }

  @Test func lateApprovalCannotOverwriteTheNewRequestsOriginalRPC() async throws {
    let pause = Pause()
    let binding = NativeArrivalB5AI.InstallBinding(authority: authority())
    let old = request()
    let current = request()
    let oldRPC = NativeRPCContext(caller: .page, ownerID: "old")
    let newRPC = NativeRPCContext(caller: .pairedDevice, ownerID: "new")
    let ports = binding.ports(baseInstall(authorize: { request, _ in
      if request.operationId == old.operationId { await pause.wait() }
      return true
    }), codingAI: { [self] request, _, rpc in
      #expect(rpc?.requestID == newRPC.requestID)
      return observed(request)
    }, helper: { _, _, _ in throw Failure.denied })
    let pending = Task { try await ports.authorize(old, oldRPC) }
    await pause.waitUntilEntered()
    #expect(try await ports.authorize(current, newRPC))
    await pause.release()
    await #expect(throws: CancellationError.self) { _ = try await pending.value }
    #expect(try await ports.codingAI(current, .init(reference: "synthetic-stage", sha256: current.package.sha256)) == .completed)
    await binding.stop()
  }

  private struct InstallerFixture: Sendable {
    let directory: URL
    let tools: URL
    let installer: BackendAIToolInstaller
    let authority: BackendArrivalW4AI.Authority
    let ownership: BackendAIToolInstaller.ArrivalOwnership
    let ports: BackendCloudToolsInstallers.Arrival
    let manifest: BackendArrivalPrograms.Manifest

    static func make() async throws -> Self {
      let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("arrival-g43-installer-" + UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let tools = directory.appendingPathComponent("tools", isDirectory: true)
      try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
      let bytes = Data("g43 synthetic package bytes; never executed".utf8)
      let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
      let ai = BackendArrivalW4AI.Authority(subject: "scratch-g43-installer", deviceId: "10000000-0000-4000-8000-000000000043",
        lifetime: CloudArrivalWriteLifetime(), check: {})
      let installer = BackendAIToolInstaller(dependencies: .init(loginPath: { throw Failure.denied },
        lookup: { _, _ in nil }, installed: { _, _ in (nil, nil) }, resetCaches: {}, publish: { _ in },
        scratch: directory.appendingPathComponent("staging"), home: directory.path, environment: [:]))
      let ownership = BackendAIToolInstaller.ArrivalOwnership(toolsRoot: tools, authority: ai,
        disposition: { _ in .required }, authorize: { _, _ in true }, consent: { _ in .satisfied },
        withOwnerMutation: { _, operation in try operation() })
      let manifest = BackendArrivalPrograms.Manifest(toolId: "codex", source: .vendor, package: "codex",
        version: "1.2.3", executableNames: ["codex"])
      let package = BackendArrivalPrograms.Package(source: .vendor, package: "codex", version: "1.2.3",
        sha256: hash, artifactId: "synthetic-official-codex")
      let address = try #require(URL(string: "https://github.com/openai/codex/releases/download/rust-v1.2.3/codex"))
      let ports = await installer.arrival(ownership: ownership, io: .init(resolve: { _, _ in
        .init(package: package, url: address, bytes: Int64(bytes.count), executableName: "codex", layout: .executable)
      }, download: { _, destination in try bytes.write(to: destination) },
        unpack: { _, package, executable in try Data(contentsOf: package).write(to: executable) },
        version: { executable, _, _ in
          guard try Data(contentsOf: executable) == bytes else { return nil }
          return "1.2.3"
        }))
      return .init(directory: directory, tools: tools, installer: installer, authority: ai,
        ownership: ownership, ports: ports, manifest: manifest)
    }

    func request() async throws -> BackendArrivalPrograms.Request {
      let package = try await ports.resolveOfficial(manifest, "macos-arm64")
      return .init(operationId: UUID(), manifest: manifest, package: package,
        platform: "macos-arm64", destination: .appOwned(tools.appendingPathComponent("codex", isDirectory: true)))
    }
    func clean() throws { try FileManager.default.removeItem(at: directory) }
  }

  @Test func retainedInstallerStageIsConsumedByTheSameActualOwner() async throws {
    let fixture = try await InstallerFixture.make()
    defer { try? fixture.clean() }
    let composition = try await ArrivalB10CompositionTests.Fixture()
    do {
      composition.production.arrivalB5InstallerOwner = fixture.installer
      let retained = try composition.production.arrivalB5Installer()
      #expect(retained === fixture.installer)
      let observation = try await retained.arrivalObservation(ownership: fixture.ownership)
      let binding = NativeArrivalB5AI.InstallBinding(authority: fixture.authority)
      let base = fixture.ports
      let ports = binding.ports(base, codingAI: { request, artifact, _ in
        #expect(try await base.codingAI(request, artifact) == .completed)
        return try #require(try await base.observe(request))
      }, helper: { _, _, _ in throw Failure.denied })
      let request = try await fixture.request()
      #expect(try await ports.authorize(request, nil))
      let staged = try await ports.stageVerified(request)
      #expect(try await ports.codingAI(request, staged) == .completed)
      let result = try #require(try await base.observe(request))
      #expect(result.packageSHA256 == request.package.sha256)
      #expect(result.executable.path.hasPrefix(fixture.tools.path + "/"))
      await observation.cancel()
      await binding.stop()
    } catch {
      try await composition.close()
      throw error
    }
    try await composition.close()
  }

  @Test func failedObservationReleasesOnlyItsRetainedInstallerStages() async throws {
    let fixture = try await InstallerFixture.make()
    defer { try? fixture.clean() }
    let request = try await fixture.request()
    let staged = try await fixture.ports.stageVerified(request)
    let trace = Trace()
    await #expect(throws: Failure.incomplete) {
      _ = try await NativeArrivalB5AI.observe(check: { try await fixture.authority.check() }, acquire: [
        { try await fixture.installer.arrivalObservation(ownership: fixture.ownership) },
        { throw Failure.incomplete }
      ], stopped: { trace.add("stopped") })
    }
    await #expect(throws: BackendAIToolInstaller.ArrivalFailure.untrustedPackage) {
      _ = try await fixture.ports.codingAI(request, staged)
    }
    #expect(trace.events == ["stopped"])
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.directory.appendingPathComponent("staging").path).isEmpty)
  }

  @Test func anotherAdapterCannotConsumeOrReleaseTheRetainedInstallersStage() async throws {
    let fixture = try await InstallerFixture.make()
    defer { try? fixture.clean() }
    let request = try await fixture.request()
    #expect(try await fixture.ports.authorize(request, nil))
    let artifact = try await fixture.ports.stageVerified(request)
    let other = BackendAIToolInstaller.ArrivalOwnership(toolsRoot: fixture.tools, authority: authority(),
      disposition: { _ in .required }, authorize: { _, _ in true }, consent: { _ in .satisfied },
      withOwnerMutation: { _, _ in throw Failure.denied })
    let foreign = await fixture.installer.arrival(ownership: other)
    await #expect(throws: BackendAIToolInstaller.ArrivalFailure.integrity) {
      _ = try await foreign.codingAI(request, artifact)
    }
    #expect(try await fixture.ports.codingAI(request, artifact) == .completed)
    #expect(try await fixture.ports.observe(request)?.packageSHA256 == request.package.sha256)
  }

  private nonisolated func signInValue(_ requirement: BackendArrivalProgramSignIns.Requirement, state: String) -> NativeRPCValue {
    .object([.init("provider", .string(requirement.provider)), .init("profileId", .string(requirement.profileId)),
      .init("state", .string(state))])
  }

  @Test(arguments: ["signed-out", "unknown", "signed-in"])
  func providerStatusAloneNeverInventsARotatingCredentialException(state: String) async throws {
    let ai = authority()
    let evidence = NativeArrivalB5AI.ProviderRequirements(authority: ai)
    _ = try await evidence.read([], using: { _ in [] })
    let requirement = BackendArrivalProgramSignIns.Requirement(provider: "codex", profileId: "approved-profile")
    let rpc = NativeRPCContext(caller: .nativeApp, ownerID: "g43-ui")
    let ports = NativeArrivalB5AI.providerAuth(authority: ai, readContext: rpc, evidence: evidence,
      invoke: { [self] _, _, _ in signInValue(requirement, state: state) })
    let result = try await ports.inspect(requirement)
    #expect(result == (state == "signed-in" ? .signedIn : .unavailable))
    #expect(try await !ports.authorize(requirement, rpc))
  }

  @Test func providerAttestationOpensOnlyItsExistingActionWithOriginalRPC() async throws {
    let trace = Trace()
    let ai = authority()
    let evidence = NativeArrivalB5AI.ProviderRequirements(authority: ai)
    let requirement = BackendArrivalProgramSignIns.Requirement(provider: "claude", profileId: "approved-profile")
    _ = try await evidence.read([], using: { _ in [requirement] })
    let rpc = NativeRPCContext(caller: .pairedDevice, ownerID: "g43-authorized-provider", capabilities: ["signin"])
    let ports = NativeArrivalB5AI.providerAuth(authority: ai,
      readContext: .init(caller: .internalEngine, ownerID: "g43-lifecycle"), evidence: evidence,
      invoke: { [self] channel, args, original in
        #expect(original.requestID == rpc.requestID)
        #expect(original.ownerID == rpc.ownerID)
        trace.add(channel)
        if channel == "profiles:signin" { return signInValue(requirement, state: "signed-out") }
        #expect(channel == "profiles:signin-start")
        #expect(args == [.string(requirement.profileId)])
        return .null
      })
    let inspect = try #require(ports.inspectWithContext)
    #expect(try await inspect(requirement, rpc) == .deviceBoundRotatingSignIn)
    #expect(try await ports.authorize(requirement, rpc))
    let open = try #require(ports.openProviderSignInWithContext)
    try await open(requirement, rpc)
    #expect(trace.events == ["profiles:signin", "profiles:signin-start"])
  }

  @Test func missingProviderEvidenceIsUnavailableRatherThanCompleteZero() async throws {
    let evidence = NativeArrivalB5AI.ProviderRequirements(authority: authority())
    let requirement = BackendArrivalProgramSignIns.Requirement(provider: "gemini")
    await #expect(throws: NativeArrivalB5AI.Unavailable.providerEvidence) { _ = try await evidence.requiresSignIn(requirement) }
    _ = try await evidence.read([], using: { _ in [] })
    #expect(try await !evidence.requiresSignIn(requirement))
    await #expect(throws: Failure.incomplete) { _ = try await evidence.read([], using: { _ in throw Failure.incomplete }) }
    await #expect(throws: NativeArrivalB5AI.Unavailable.providerEvidence) { _ = try await evidence.requiresSignIn(requirement) }
  }

  @Test func lateProviderEvidenceCannotRestoreASupersededRequirement() async throws {
    let pause = Pause()
    let evidence = NativeArrivalB5AI.ProviderRequirements(authority: authority())
    let old = BackendArrivalProgramSignIns.Requirement(provider: "codex", profileId: "old")
    let current = BackendArrivalProgramSignIns.Requirement(provider: "codex", profileId: "current")
    let pending = Task {
      try await evidence.read([], using: { _ in
        await pause.wait()
        return [old]
      })
    }
    await pause.waitUntilEntered()
    _ = try await evidence.read([], using: { _ in [current] })
    await pause.release()
    await #expect(throws: BackendArrivalW4AI.Failure.staleCatalog) { _ = try await pending.value }
    #expect(try await evidence.requiresSignIn(current))
    #expect(try await !evidence.requiresSignIn(old))
  }

  @Test(arguments: ["provider", "profile"])
  func providerObservationMustMatchTheActualRequestedOwner(mismatch: String) async throws {
    let ai = authority()
    let evidence = NativeArrivalB5AI.ProviderRequirements(authority: ai)
    let requirement = BackendArrivalProgramSignIns.Requirement(provider: "codex", profileId: "requested")
    _ = try await evidence.read([], using: { _ in [requirement] })
    let other = BackendArrivalProgramSignIns.Requirement(provider: mismatch == "provider" ? "claude" : requirement.provider,
      profileId: mismatch == "profile" ? "different" : requirement.profileId)
    let ports = NativeArrivalB5AI.providerAuth(authority: ai, readContext: .init(caller: .nativeApp, ownerID: "g43-ui"),
      evidence: evidence, invoke: { [self] _, _, _ in signInValue(other, state: "signed-in") })
    await #expect(throws: BackendArrivalW4AI.Failure.invalidEntry) { _ = try await ports.inspect(requirement) }
  }

  @Test(arguments: ["account", "attachment", "missing-rpc"])
  func cancelledOrUnattributedProviderActionNeverReachesTheProvider(fence: String) async throws {
    let trace = Trace()
    let account = CloudArrivalWriteLifetime()
    let ai = authority(account)
    let evidence = NativeArrivalB5AI.ProviderRequirements(authority: ai)
    let requirement = BackendArrivalProgramSignIns.Requirement(provider: "codex")
    _ = try await evidence.read([], using: { _ in [requirement] })
    let rpc = NativeRPCContext(caller: .pairedDevice, ownerID: "g43-approved")
    let ports = NativeArrivalB5AI.providerAuth(authority: ai, readContext: rpc, evidence: evidence,
      invoke: { _, _, _ in trace.add("unexpected-provider-call"); return .null })
    if fence == "account" { account.invalidate() }
    if fence == "attachment" { ai.stop() }
    let open = try #require(ports.openProviderSignInWithContext)
    await #expect(throws: (any Error).self) { try await open(requirement, fence == "missing-rpc" ? nil : rpc) }
    #expect(trace.events.isEmpty)
  }

  private func signing(_ fixture: ArrivalB4Fixture, trace: Trace,
    recover: (@Sendable () async throws -> Void)? = nil) async throws -> NativeArrivalB4Signing.Owners {
    NativeArrivalB4Signing.recovering(signing: await fixture.owner.signingPorts(),
      provisioning: await fixture.owner.provisioningPorts(), manual: try await fixture.owner.manualAccess(),
      recover: recover ?? { trace.add("recover") })
  }

  @Test func signingFactoryAdaptersRetainTheSameNativeOwnerAndCustody() async throws {
    let fixture = try ArrivalB4Fixture()
    defer { fixture.cleanup() }
    let trace = Trace()
    let ports = try await signing(fixture, trace: trace)
    #expect(trace.events.isEmpty)
    #expect(fixture.native.events.isEmpty)
    let discovery = try await ports.signing.capture.discover()
    #expect(!discovery.candidates.isEmpty)
    #expect(trace.events == ["recover"])
    let candidate = try #require(discovery.candidates.first { $0 == fixture.candidate() })
    _ = try await ports.signing.capture.export(candidate)
    #expect(fixture.native.events.contains { $0.hasPrefix("export:") })
    let original = try fixture.signing()
    try await ports.signing.capture.captured?(original)
    let retained = try await fixture.custody.knownSigning(original.candidate)
    #expect(retained?.identity == original.identity)
  }

  @Test func signingRootLinkIsWeakAndRefusesAnotherNativeOwner() throws {
    let fixture = try ArrivalB4Fixture()
    defer { fixture.cleanup() }
    let link = NativeArrivalB4Signing.RootOwner()
    #expect(throws: BackendNativeSigningOwner.Failure.unavailable(.configuredRoots)) { _ = try link.current() }
    try link.bind(fixture.owner)
    #expect(try link.current() === fixture.owner)
    #expect(throws: BackendNativeSigningOwner.Failure.changed) { try link.bind(fixture.owner) }
  }

  @Test func signingRecoveryFailureCannotReadOrReplaceTheSourceIdentity() async throws {
    let fixture = try ArrivalB4Fixture()
    defer { fixture.cleanup() }
    let trace = Trace()
    let ports = try await signing(fixture, trace: trace, recover: { throw Failure.incomplete })
    await #expect(throws: Failure.incomplete) { _ = try await ports.signing.capture.discover() }
    let outcome = await BackendArrivalSigning.importIdentity(try fixture.signing(), ports: ports.signing.place)
    #expect(outcome.outcome == .waiting)
    #expect(fixture.native.events.isEmpty)
  }

  @Test(arguments: [false, true])
  func signingZeroCoverageAndFailedRootsStayDistinct(incomplete: Bool) async throws {
    let fixture = try ArrivalB4Fixture()
    defer { fixture.cleanup() }
    fixture.memory.complete = !incomplete
    fixture.native.configure {
      $0.firstPurpose = .machineIdentity
      $0.otherPurpose = .machineIdentity
    }
    let ports = try await signing(fixture, trace: Trace())
    let original = try fixture.signing()
    let captured = await BackendArrivalSigning.capture(known: incomplete ? [original] : [], keyEpoch: 1, ports: ports.signing.capture)
    #expect(captured.complete == !incomplete)
    #expect(captured.records == (incomplete ? [original] : []))
    if !incomplete {
      let provisioning = try await ports.provisioning.capture.discover()
      #expect(provisioning.files.isEmpty)
      #expect(provisioning.waiting.isEmpty)
    }
  }

  @Test func recoveredSigningImportChangesOnlyTheManagedCopy() async throws {
    let fixture = try ArrivalB4Fixture()
    defer { fixture.cleanup() }
    let source = URL(fileURLWithPath: try fixture.paths.project(fixture.source))
    let before = try Data(contentsOf: source)
    let trace = Trace()
    let ports = try await signing(fixture, trace: trace)
    let result = await BackendArrivalSigning.importIdentity(try fixture.signing(), ports: ports.signing.place)
    #expect(result.outcome == .applied)
    #expect(result.keychain == (try BackendArrivalSigning.managedKeychain()))
    #expect(try Data(contentsOf: source) == before)
    #expect(trace.events == ["recover"])
    #expect(!fixture.native.events.contains { ["default", "login", "register", "search-list", "delete-source"].contains($0) })
  }

  @Test(arguments: ["account", "attachment", "foreign-account", "foreign-current"])
  func signingFinalCommitRequiresBothExactFences(fence: String) throws {
    let account = CloudArrivalWriteLifetime()
    let attachment = CloudArrivalWriteLifetime()
    let other = CloudArrivalWriteLifetime()
    let trace = Trace()
    if fence == "account" { account.invalidate() }
    if fence == "attachment" { attachment.invalidate() }
    let pair = BackendArrivalW3Keys.MutationAuthority(account: fence == "foreign-account" ? other : account, attachment: attachment)
    try BackendArrivalW3Keys.$mutationAuthority.withValue(pair) {
      try CloudArrivalWriteLifetime.$current.withValue(fence == "foreign-current" ? other : account) {
        #expect(throws: CancellationError.self) {
          try NativeArrivalB4Signing.finalMutationUnderAccount(account) { trace.add("write") }
        }
      }
    }
    #expect(trace.events.isEmpty)
  }

  @Test func signingFinalCommitPreservesTheTransitiveOwnersLastCheck() throws {
    let account = CloudArrivalWriteLifetime()
    let attachment = CloudArrivalWriteLifetime()
    let trace = Trace()
    try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try BackendArrivalW3Keys.$ownerMutationCheck.withValue({ throw Failure.denied }) {
        try BackendArrivalB1FileAuthority.withMutation(account: account) {
          #expect(throws: Failure.denied) {
            try NativeArrivalB4Signing.finalMutationUnderAccount(account) { trace.add("write") }
          }
        }
      }
    }
    #expect(trace.events.isEmpty)
  }

  @Test func signingFinalCommitUsesTheRealFileOwnersAcquisition() throws {
    let account = CloudArrivalWriteLifetime()
    let attachment = CloudArrivalWriteLifetime()
    let trace = Trace()
    try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
      try BackendArrivalB1FileAuthority.withMutation(account: account) {
        try NativeArrivalB4Signing.finalMutationUnderAccount(account) {
          trace.add("owner-write")
          try BackendArrivalW3Keys.withCurrentOwnerMutation { trace.add("transitive-write") }
        }
      }
    }
    #expect(trace.events == ["owner-write", "transitive-write"])
    attachment.invalidate()
    #expect(account.isActive)
  }

  @Test func newlyHandedSigningManualRemainsInaccessibleToAITools() async throws {
    let fixture = try ArrivalB4Fixture()
    defer { fixture.cleanup() }
    let trace = Trace()
    let owned = try await signing(fixture, trace: trace)
    let coordinator = BackendArrivalW8Delete(deviceId: ArrivalB4Fixture.device, lifetime: fixture.account,
      ports: .init(check: { trace.add("account-read") }, syncEnabled: { _ in true }, mark: { _, _ in nil },
        target: { _ in nil }, owners: { trace.add("owner-read"); return [:] },
        manuals: { trace.add("manual-read"); return [owned.manual] },
        history: { _, _ in trace.add("history-read"); throw Failure.denied },
        publish: { _, _ in throw Failure.denied }, sourceChanged: { _ in }, macName: { _ in "Synthetic" }))
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.contents(allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.open("identity", version: nil, allowBin: false) }
    await #expect(throws: BackendArrivalW8Delete.Failure.manualOnly) { _ = try await coordinator.putBack("group", projectId: nil, allowBin: false) }
    #expect(trace.events.isEmpty)
    await coordinator.stop()
  }
}
