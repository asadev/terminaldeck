import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Write-only lane: fixtures exercise the adapter and real lifetime/digest owners.
/// The injected executor is NOT a production package/dependency supplier.
final class ArrivalG80Tests: XCTestCase, @unchecked Sendable {
  private typealias P = BackendArrivalPrograms
  private typealias H = BackendArrivalHelperInstall
  private enum Rejection: Error, Equatable { case denied, dependency, original, receipt, unavailable }
  private enum FinalChange { case none, account, attachment, grant, original, mark }

  private final class State: @unchecked Sendable {
    struct Values {
      var calls: [String] = []
      var staged: P.Request?
      var authorized: NativeRPCContext?
      var executed: NativeRPCContext?
      var consent = P.Consent.satisfied
      var allowed = true
      var mark = P.Disposition.required
      var dependenciesComplete = true
      var finalChange = FinalChange.none
      var expectedOriginal = "original-1"
      var original = "original-1"
      var grantCurrent = true
      var tamperStage = false
      var echoPackage = false
      var corruptInstalledPackage = false
      var installed = false
      var commits = 0
      var drains = 0
      var cleanupFailures = 0
      var stagePaths: [URL] = []
    }
    private let lock = NSLock()
    private var values = Values()
    func read<T>(_ body: (Values) throws -> T) rethrows -> T { try lock.withLock { try body(values) } }
    func edit<T>(_ body: (inout Values) throws -> T) rethrows -> T { try lock.withLock { try body(&values) } }
    func record(_ call: String) { edit { $0.calls.append(call) } }
  }

  private actor Gate {
    private var began = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private let stream = AsyncStream<Void>.makeStream()
    func wait() async throws {
      began = true
      let waiting = startedWaiters
      startedWaiters.removeAll()
      for waiter in waiting { waiter.resume() }
      var iterator = stream.stream.makeAsyncIterator()
      _ = await iterator.next()
      try Task.checkCancellation()
    }
    func started() async {
      if began { return }
      await withCheckedContinuation { startedWaiters.append($0) }
    }
    func release() { stream.continuation.finish() }
  }

  private struct Fixture: Sendable {
    let root: URL
    let state: State
    let authority: BackendArrivalW4AI.Authority
    let ownership: BackendAIToolInstaller.ArrivalOwnership
    let attachment: BackendCloudToolsInstallers.HelperAttachment
    let manifest: P.Manifest
    let package: P.Package
    let bytes: Data
    let rpc: NativeRPCContext

    static func make(source: P.Source = .npm, consent: Bool = false,
      executionGate: Gate? = nil, drainGate: Gate? = nil) throws -> Self {
      let root = Bundle(for: ArrivalG80Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ArrivalG80-" + UUID().uuidString,
        isDirectory: true).resolvingSymlinksInPath()
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let state = State()
      let authority = BackendArrivalW4AI.Authority(subject: "synthetic-account", deviceId: "synthetic-mac",
        lifetime: CloudArrivalWriteLifetime(), check: {})
      let bytes = Data("helper 2.4.6\nverified dependency fixture\n".utf8)
      let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
      let manifest = P.Manifest(toolId: "project-helper", source: source, package: "fixture-helper", version: "2.4.6",
        executableNames: ["fixture-helper"], verification: .init(sha256: digest), requiresOSConsent: consent)
      let package = P.Package(source: source, package: manifest.package, version: "2.4.6", sha256: digest,
        artifactId: "official-fixture-2.4.6")
      let tools = root.appendingPathComponent("tools", isDirectory: true)
      let ownership = BackendAIToolInstaller.ArrivalOwnership(toolsRoot: tools, authority: authority,
        disposition: { _ in state.read { $0.mark } }, authorize: { _, rpc in
          state.edit { $0.authorized = rpc }
          return state.read { $0.allowed }
        }, consent: { _ in state.read { $0.consent } }, withOwnerMutation: { _, work in
          try state.edit { value in
            switch value.finalChange {
            case .none: break
            case .account: authority.lifetime.invalidate()
            case .attachment: authority.stop()
            case .grant: value.grantCurrent = false
            case .original: value.original = "original-2"
            case .mark: value.mark = .notOnThisDevice
            }
            // This is the synthetic true writer's transaction, not an adapter lock.
            try authority.withMutation {
              guard value.grantCurrent, value.mark == .required else { throw Rejection.denied }
              guard value.expectedOriginal == value.original else { throw Rejection.original }
              try work()
              value.commits += 1
            }
          }
        })
      let adapter = BackendCloudToolsInstallers.Arrival(disposition: ownership.disposition,
        resolveOfficial: { _, _ in state.record("resolve"); return package }, observe: { request in
          state.record("observe")
          guard state.read({ $0.installed }) else { return nil }
          guard case .appOwned(let destination) = request.destination else { throw H.Failure.destination }
          let installed = destination.appendingPathComponent(".arrival/" + package.sha256, isDirectory: true)
          let actual = try BackendAIToolInstaller.arrivalDigest(installed.appendingPathComponent("package"))
          let executable = installed.appendingPathComponent("fixture-helper")
          let text = try String(contentsOf: executable, encoding: .utf8)
          let version = text.hasPrefix("helper 2.4.6\n") ? "2.4.6" : "9.9.9"
          return .init(version: version, packageSHA256: state.read({ $0.echoPackage }) ? package.sha256 : actual.sha256,
            executableName: "fixture-helper", executable: executable,
            packageVerified: true, executableVerified: true)
        }, authorize: { request, rpc in
          state.record("authorize")
          return try await ownership.authorize(request, rpc)
        }, osConsent: { request in
          state.record("consent")
          return try await ownership.consent(request)
        }, stageVerified: { request in
          state.record("stage")
          guard case .appOwned(let destination) = request.destination,
            destination == tools.appendingPathComponent(manifest.toolId, isDirectory: true) else { throw H.Failure.destination }
          let staged = root.appendingPathComponent("staged-" + request.operationId.uuidString)
          let data = state.read { $0.tamperStage } ? Data("tampered".utf8) : bytes
          try data.write(to: staged, options: .withoutOverwriting)
          state.edit { $0.staged = request; $0.stagePaths.append(staged) }
          // Deliberately dishonest in the tamper scenario: the final owner must hash bytes.
          return .init(reference: staged.path, sha256: package.sha256)
        }, codingAI: { _, _ in state.record("coding"); return .completed }, helper: { _, _ in
          state.record("legacy-helper")
          throw Rejection.unavailable
        }, changed: { _ in })
      let events = AsyncStream<BackendArrivalW4AI.Event>.makeStream()
      let observation = BackendArrivalW4AI.Observation(events: events.stream, cancel: {
        if let drainGate {
          do { try await drainGate.wait() }
          catch { state.record("drain-gate-cancelled") }
        }
        state.edit { $0.drains += 1 }
        for file in state.read({ $0.stagePaths }) {
          do { try FileManager.default.removeItem(at: file) }
          catch { state.edit { $0.cleanupFailures += 1 } }
        }
        events.continuation.finish()
      })
      let attachment = BackendCloudToolsInstallers.helperAttachment(adapter, ownership: ownership,
        observation: observation, execute: { request, artifact, rpc in
          state.record("execute")
          state.edit { $0.executed = rpc }
          if let executionGate { try await executionGate.wait() }
          guard state.read({ $0.staged }) == request else { throw Rejection.receipt }
          guard state.read({ $0.dependenciesComplete }) else { throw Rejection.dependency }
          let staged = URL(fileURLWithPath: artifact.reference)
          guard try BackendAIToolInstaller.arrivalDigest(staged).sha256 == request.package.sha256 else { throw H.Failure.integrity }
          guard case .appOwned(let destination) = request.destination else { throw H.Failure.destination }
          try ownership.withOwnerMutation(request) {
            let installed = destination.appendingPathComponent(".arrival/" + request.package.sha256, isDirectory: true)
            try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
            let data = try Data(contentsOf: staged)
            try data.write(to: installed.appendingPathComponent("package"))
            try data.write(to: installed.appendingPathComponent("fixture-helper"))
          }
          state.edit { $0.installed = true }
          let installed = destination.appendingPathComponent(".arrival/" + request.package.sha256, isDirectory: true)
          if state.read({ $0.corruptInstalledPackage }) {
            try Data("forged cached package".utf8).write(to: installed.appendingPathComponent("package"))
          }
          // The independent observe port still reads real fixture files afterwards.
          return .init(version: package.version, packageSHA256: package.sha256,
            executableName: "fixture-helper", executable: installed.appendingPathComponent("fixture-helper"),
            packageVerified: true, executableVerified: true)
        })
      let rpc = NativeRPCContext(caller: .pairedDevice, ownerID: "synthetic-serving-caller",
        origin: URL(string: "https://fixture.test"), capabilities: ["tools.install"])
      return .init(root: root, state: state, authority: authority, ownership: ownership,
        attachment: attachment, manifest: manifest, package: package, bytes: bytes, rpc: rpc)
    }
    var request: P.Request {
      .init(operationId: UUID(), manifest: manifest, package: package, platform: "macos-arm64", destination: .helper)
    }
    func stage(_ request: P.Request, rpc: NativeRPCContext? = nil) async throws -> P.Artifact {
      guard try await attachment.arrival.authorize(request, rpc) else { throw Rejection.denied }
      if request.manifest.requiresOSConsent {
        guard try await attachment.arrival.osConsent(request) == .satisfied else { throw Rejection.denied }
      }
      return try await attachment.arrival.stageVerified(request)
    }
    func dispose() async throws {
      await attachment.observation.cancel()
      XCTAssertEqual(state.read { $0.cleanupFailures }, 0)
      try FileManager.default.removeItem(at: root)
    }
  }

  private func reject(expecting expected: (@Sendable (any Error) -> Bool)? = nil,
    _ work: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
    do {
      try await work()
      XCTFail("Required refusal did not occur", file: file, line: line)
    } catch {
      if let expected { XCTAssertTrue(expected(error), "Unexpected refusal", file: file, line: line) }
    }
  }

  func testExactHelperRequestArtifactDependencyAndRPCReachExecutor() async throws {
    for source in [P.Source.npm, .brew, .vendor] {
      let f = try Fixture.make(source: source, consent: true), request = f.request
      let artifact = try await f.stage(request, rpc: f.rpc)
      let result = try await f.attachment.arrival.helper(request, artifact)
      XCTAssertEqual(result, .completed)
      let actual = try XCTUnwrap(f.state.read { $0.staged })
      XCTAssertEqual(actual.operationId, request.operationId)
      XCTAssertEqual(actual.manifest, request.manifest)
      XCTAssertEqual(actual.package, request.package)
      XCTAssertEqual(actual.destination, .appOwned(f.ownership.toolsRoot.appendingPathComponent(request.manifest.toolId, isDirectory: true)))
      XCTAssertTrue(H.sameRPC(f.rpc, f.state.read { $0.executed }))
      XCTAssertEqual(f.state.read { $0.commits }, 1)
      XCTAssertFalse(f.state.read { $0.calls }.contains("legacy-helper"))
      XCTAssertEqual(f.state.read { $0.calls }.filter { $0 == "consent" }.count, 1)
      try await f.dispose()
    }
  }

  func testTamperedStagedPackageCannotUseEchoedDigest() async throws {
    let f = try Fixture.make(), request = f.request
    f.state.edit { $0.tamperStage = true }
    let artifact = try await f.stage(request)
    await reject(expecting: { ($0 as? H.Failure) == .integrity }) { _ = try await f.attachment.arrival.helper(request, artifact) }
    XCTAssertEqual(f.state.read { $0.commits }, 0)
    try await f.dispose()
  }

  func testEchoedInstalledDigestCannotHidePhysicalPackageTampering() async throws {
    let f = try Fixture.make(), request = f.request
    f.state.edit { $0.echoPackage = true; $0.corruptInstalledPackage = true }
    let artifact = try await f.stage(request)
    await reject(expecting: { ($0 as? H.Failure) == .integrity }) { _ = try await f.attachment.arrival.helper(request, artifact) }
    XCTAssertEqual(f.state.read { $0.commits }, 1)
    XCTAssertTrue(f.state.read { $0.calls }.contains("observe"))
    try await f.dispose()
  }

  func testMissingDependenciesNeverComplete() async throws {
    let f = try Fixture.make(), request = f.request
    f.state.edit { $0.dependenciesComplete = false }
    let artifact = try await f.stage(request)
    await reject(expecting: { ($0 as? Rejection) == .dependency }) { _ = try await f.attachment.arrival.helper(request, artifact) }
    XCTAssertEqual(f.state.read { $0.commits }, 0)
    try await f.dispose()
  }

  func testLatestAndGlobalDestinationCannotReachStage() async throws {
    let f = try Fixture.make(), original = f.request
    let latest = P.Package(source: original.package.source, package: original.package.package, version: "latest",
      sha256: original.package.sha256, artifactId: original.package.artifactId)
    let bad = [P.Request(operationId: original.operationId, manifest: original.manifest, package: latest,
      platform: original.platform, destination: .helper),
      P.Request(operationId: UUID(), manifest: original.manifest, package: original.package,
        platform: original.platform, destination: .appOwned(URL(fileURLWithPath: "/usr/local/bin")))]
    for request in bad {
      await reject { _ = try await f.stage(request) }
    }
    XCTAssertFalse(f.state.read { $0.calls }.contains("stage"))
    XCTAssertFalse(f.state.read { $0.calls }.contains("legacy-helper"))
    try await f.dispose()
  }

  func testConsentCannotBeSkippedAndWaitingDoesNotStage() async throws {
    let f = try Fixture.make(consent: true), request = f.request
    _ = try await f.attachment.arrival.authorize(request, f.rpc)
    await reject { _ = try await f.attachment.arrival.stageVerified(request) }
    f.state.edit { $0.consent = .waiting }
    let consent = try await f.attachment.arrival.osConsent(request)
    XCTAssertEqual(consent, .waiting)
    await reject { _ = try await f.attachment.arrival.stageVerified(request) }
    XCTAssertFalse(f.state.read { $0.calls }.contains("stage"))
    try await f.dispose()
  }

  func testDeniedOriginalRPCDoesNotTurnIntoLifecycleAuthority() async throws {
    let f = try Fixture.make(), request = f.request
    f.state.edit { $0.allowed = false }
    let allowed = try await f.attachment.arrival.authorize(request, f.rpc)
    XCTAssertFalse(allowed)
    await reject { _ = try await f.attachment.arrival.stageVerified(request) }
    XCTAssertTrue(H.sameRPC(f.rpc, f.state.read { $0.authorized }))
    XCTAssertFalse(f.state.read { $0.calls }.contains("execute"))
    try await f.dispose()
  }

  func testAccountAndAttachmentStopRejectInsideActualFinalOwner() async throws {
    for change in [FinalChange.account, .attachment] {
      let f = try Fixture.make(), request = f.request
      let artifact = try await f.stage(request, rpc: f.rpc)
      f.state.edit { $0.finalChange = change }
      await reject(expecting: { $0 is CancellationError }) { _ = try await f.attachment.arrival.helper(request, artifact) }
      XCTAssertEqual(f.state.read { $0.commits }, 0)
      XCTAssertFalse(f.state.read { $0.installed })
      try await f.dispose()
    }
  }

  func testOriginalGrantAndLocalMarkAreRecheckedAtOwnerCommit() async throws {
    for change in [FinalChange.original, .grant, .mark] {
      let f = try Fixture.make(), request = f.request
      let artifact = try await f.stage(request, rpc: f.rpc)
      f.state.edit { $0.finalChange = change }
      await reject { _ = try await f.attachment.arrival.helper(request, artifact) }
      XCTAssertEqual(f.state.read { $0.commits }, 0)
      try await f.dispose()
    }
  }

  func testChangedRequestOrReceiptCannotReuseAuthorization() async throws {
    for changeArtifact in [false, true] {
      let f = try Fixture.make(), original = f.request
      let artifact = try await f.stage(original, rpc: f.rpc)
      let request = changeArtifact ? original : f.request
      let supplied = changeArtifact ? P.Artifact(reference: artifact.reference + "-other", sha256: artifact.sha256) : artifact
      await reject { _ = try await f.attachment.arrival.helper(request, supplied) }
      XCTAssertFalse(f.state.read { $0.calls }.contains("execute"))
      try await f.dispose()
    }
  }

  func testWrongAccountCannotUseBoundG49Execution() async throws {
    let f = try Fixture.make(), original = f.request
    let artifact = try await f.stage(original, rpc: f.rpc)
    let exact = try H.concrete(original, root: f.ownership.toolsRoot)
    let bound = H.Execution(request: exact, artifact: artifact, rpc: f.rpc, authority: f.authority,
      execute: { _, _, _ in throw Rejection.unavailable }, inspect: { _ in throw Rejection.unavailable })
    await H.$execution.withValue(bound) {
      await reject(expecting: { ($0 as? H.Failure) == .changed }) { _ = try await H.install(exact, artifact: artifact, rpc: f.rpc, lifetime: CloudArrivalWriteLifetime()) }
    }
    XCTAssertFalse(f.state.read { $0.calls }.contains("execute"))
    try await f.dispose()
  }

  func testUnboundG49IsUnavailableBeforeAnyOwnerRead() async throws {
    let f = try Fixture.make(), original = f.request
    let exact = try H.concrete(original, root: f.ownership.toolsRoot)
    await reject(expecting: { ($0 as? H.Failure) == .unavailable }) { _ = try await H.install(exact, artifact: .init(reference: "opaque", sha256: exact.package.sha256),
      rpc: f.rpc, lifetime: f.authority.lifetime) }
    XCTAssertTrue(f.state.read { $0.calls }.isEmpty)
    try await f.dispose()
  }

  func testFreshVersionReadbackRejectsCachedInstalledFlag() async throws {
    let f = try Fixture.make(), request = f.request
    let artifact = try await f.stage(request)
    _ = try await f.attachment.arrival.helper(request, artifact)
    let exact = try XCTUnwrap(f.state.read { $0.staged })
    guard case .appOwned(let destination) = exact.destination else { return XCTFail("No exact destination") }
    let file = destination.appendingPathComponent(".arrival/" + f.package.sha256 + "/fixture-helper")
    try Data("helper 9.9.9\n".utf8).write(to: file)
    XCTAssertTrue(f.state.read { $0.installed })
    await reject { _ = try await f.attachment.arrival.observe(request) }
    try await f.dispose()
  }

  func testSymlinkEscapeCannotBecomePhysicalObservation() async throws {
    let f = try Fixture.make(), request = f.request
    let artifact = try await f.stage(request)
    _ = try await f.attachment.arrival.helper(request, artifact)
    let exact = try XCTUnwrap(f.state.read { $0.staged })
    guard case .appOwned(let destination) = exact.destination else { return XCTFail("No exact destination") }
    let file = destination.appendingPathComponent(".arrival/" + f.package.sha256 + "/fixture-helper")
    let outside = f.root.appendingPathComponent("outside-helper")
    try f.bytes.write(to: outside)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
    await reject { _ = try await f.attachment.arrival.observe(request) }
    try await f.dispose()
  }

  func testLocalOffAndNotHereAreInertThroughRealCoordinator() async throws {
    for mark in [P.Disposition.syncOff, .notOnThisDevice] {
      let f = try Fixture.make()
      f.state.edit { $0.mark = mark }
      let owner = try P(platform: "macos-arm64", appToolsRoot: f.ownership.toolsRoot,
        ports: BackendCloudToolsInstallers.arrival(f.attachment.arrival))
      try await owner.begin(generation: "synthetic-generation", manifests: [f.manifest])
      let status = try await owner.install(toolId: f.manifest.toolId, context: f.rpc)
      XCTAssertEqual(status.state, .waiting)
      XCTAssertEqual(status.reason, mark == .syncOff ? .syncOff : .notOnThisDevice)
      XCTAssertTrue(f.state.read { $0.calls }.isEmpty)
      try await f.dispose()
    }
  }

  func testUnknownFailedAndTrueZeroInventoryStayDistinct() async throws {
    let f = try Fixture.make()
    let ports = BackendCloudToolsInstallers.arrival(f.attachment.arrival)
    let owner = try P(platform: "macos-arm64", appToolsRoot: f.ownership.toolsRoot, ports: ports)
    try await owner.begin(generation: "unknown", manifests: nil)
    let unknown = await owner.status()
    XCTAssertFalse(unknown.inventoryKnown)
    XCTAssertFalse(unknown.ready)
    try await owner.begin(generation: "zero", manifests: [])
    let zero = await owner.status()
    XCTAssertTrue(zero.inventoryKnown)
    XCTAssertTrue(zero.ready)
    try await owner.begin(generation: "incomplete", manifests: [f.manifest])
    f.state.edit { $0.dependenciesComplete = false }
    let failed = try await owner.install(toolId: f.manifest.toolId, context: f.rpc)
    XCTAssertEqual(failed.state, .waiting)
    let after = await owner.status()
    XCTAssertFalse(after.ready)
    try await f.dispose()
  }

  func testExistingCatalogReachesSameHelperAdapterWithOriginalRPC() async throws {
    let f = try Fixture.make()
    let owner = try P(platform: "macos-arm64", appToolsRoot: f.ownership.toolsRoot,
      ports: BackendCloudToolsInstallers.arrival(f.attachment.arrival))
    try await owner.begin(generation: "catalog", manifests: [f.manifest])
    let map = try BackendCloudToolsInstallers.arrivalCatalog(owner, manifests: [f.manifest])
    let install = try XCTUnwrap(map[f.manifest.toolId])
    XCTAssertEqual(Set(map.keys), [f.manifest.toolId])
    let result = try await install.perform(f.rpc)
    XCTAssertEqual(result, .completed)
    XCTAssertTrue(H.sameRPC(f.rpc, f.state.read { $0.executed }))
    XCTAssertEqual(f.state.read { $0.commits }, 1)
    try await f.dispose()
  }

  func testAttachmentStopCancelsExecutionThenDrainsExactStage() async throws {
    let gate = Gate(), f = try Fixture.make(executionGate: gate), request = f.request
    let artifact = try await f.stage(request, rpc: f.rpc)
    let task = Task { try await f.attachment.arrival.helper(request, artifact) }
    await gate.started()
    await f.attachment.observation.cancel()
    await reject(expecting: { $0 is CancellationError }) { _ = try await task.value }
    XCTAssertEqual(f.state.read { $0.commits }, 0)
    XCTAssertEqual(f.state.read { $0.drains }, 1)
    XCTAssertFalse(FileManager.default.fileExists(atPath: artifact.reference))
    await reject { _ = try await f.attachment.arrival.authorize(f.request, f.rpc) }
    try FileManager.default.removeItem(at: f.root)
  }

  func testConcurrentStopsAwaitOneDrainAndLeaveNewAttachmentAlone() async throws {
    let gate = Gate(), old = try Fixture.make(drainGate: gate), fresh = try Fixture.make()
    let first = Task { await old.attachment.observation.cancel() }
    await gate.started()
    let second = Task { await old.attachment.observation.cancel() }
    let request = fresh.request, artifact = try await fresh.stage(request)
    _ = try await fresh.attachment.arrival.helper(request, artifact)
    await gate.release()
    await first.value
    await second.value
    XCTAssertEqual(old.state.read { $0.drains }, 1)
    XCTAssertEqual(fresh.state.read { $0.drains }, 0)
    XCTAssertEqual(fresh.state.read { $0.commits }, 1)
    try FileManager.default.removeItem(at: old.root)
    try await fresh.dispose()
  }

  func testCallerCancellationDoesNotCommitOrInvokeLegacyHelper() async throws {
    let gate = Gate(), f = try Fixture.make(executionGate: gate), request = f.request
    let artifact = try await f.stage(request)
    let task = Task { try await f.attachment.arrival.helper(request, artifact) }
    await gate.started()
    task.cancel()
    await reject(expecting: { $0 is CancellationError }) { _ = try await task.value }
    XCTAssertEqual(f.state.read { $0.commits }, 0)
    XCTAssertFalse(f.state.read { $0.calls }.contains("legacy-helper"))
    try await f.dispose()
  }

  func testHelperAdapterDoesNotOpenPersonOnlyBin() async throws {
    let f = try Fixture.make(), request = f.request
    let artifact = try await f.stage(request, rpc: f.rpc)
    _ = try await f.attachment.arrival.helper(request, artifact)
    let bin = BackendArrivalW8Delete(subject: f.authority.subject, deviceId: f.authority.deviceId,
      lifetime: f.authority.lifetime, ports: .init(check: { f.state.record("bin-check") },
        syncEnabled: { _ in throw Rejection.unavailable }, mark: { _, _ in throw Rejection.unavailable },
        target: { _ in throw Rejection.unavailable }, owners: { f.state.record("bin-owners"); throw Rejection.unavailable },
        manuals: { f.state.record("bin-manual"); throw Rejection.unavailable },
        history: { _, _ in f.state.record("bin-history"); throw Rejection.unavailable },
        publish: { _, _ in throw Rejection.unavailable }, sourceChanged: { _ in }, macName: { $0 }))
    await reject { _ = try await bin.contents(allowBin: false) }
    await reject { _ = try await bin.open("fixture", version: nil, allowBin: false) }
    await reject { _ = try await bin.retainedGroups(projectId: nil, allowBin: false) }
    await reject { _ = try await bin.putBack("fixture", projectId: nil, allowBin: false) }
    XCTAssertFalse(f.state.read { $0.calls }.contains { $0.hasPrefix("bin-") })
    await bin.stop()
    try await f.dispose()
  }

  private struct NoProcess: BackendAIToolInstallRunning {
    let state: State
    func run(_ argv: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int,
      line: @escaping @Sendable (String) -> Void) async -> (ok: Bool, output: String) {
      state.record("legacy-process")
      return (false, "Fixture refuses real process execution")
    }
  }

  func testProductionDecoratorPreservesRetainedCodingStageAndDrainsItsObservation() async throws {
    let f = try Fixture.make()
    let installer = BackendAIToolInstaller(dependencies: .init(runner: NoProcess(state: f.state),
      loginPath: { "/fixture/bin" }, installed: { _, _ in (nil, nil) }, resetCaches: {}, publish: { _ in },
      scratch: f.root.appendingPathComponent("scratch", isDirectory: true), home: f.root.path, environment: [:]))
    let manifest = P.Manifest(toolId: "codex", source: .vendor, package: "codex", version: "2.4.6", executableNames: ["codex"])
    let package = P.Package(source: .vendor, package: "codex", version: "2.4.6", sha256: f.package.sha256, artifactId: "fixture-codex")
    let address = try XCTUnwrap(URL(string: "https://github.com/openai/codex/releases/download/rust-v2.4.6/codex.tar.gz"))
    let io = BackendAIToolInstaller.ArrivalIO(resolve: { _, _ in
      .init(package: package, url: address, bytes: Int64(f.bytes.count), executableName: "codex", layout: .executable)
    }, download: { _, target in try f.bytes.write(to: target) }, unpack: { _, source, target in
      try FileManager.default.copyItem(at: source, to: target)
    }, version: { _, _, _ in "2.4.6" })
    let decorated = try await BackendCloudToolsInstallers.helperAttachment(installer: installer,
      ownership: f.ownership, io: io)
    XCTAssertTrue(f.state.read { $0.calls }.isEmpty)
    _ = try await decorated.arrival.resolveOfficial(manifest, "macos-arm64")
    let request = P.Request(operationId: UUID(), manifest: manifest, package: package, platform: "macos-arm64",
      destination: .appOwned(f.ownership.toolsRoot.appendingPathComponent("codex", isDirectory: true)))
    _ = try await decorated.arrival.stageVerified(request)
    let scratch = f.root.appendingPathComponent("scratch", isDirectory: true)
    XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    await decorated.observation.cancel()
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    var iterator = decorated.observation.events.makeAsyncIterator()
    let end = await iterator.next()
    if end != nil { XCTFail("The retained observation did not finish") }
    XCTAssertFalse(f.state.read { $0.calls }.contains("legacy-process"))
    try await f.dispose()
  }

  func testG49RejectsRPCSubstitutionBeforeExecutor() async throws {
    let f = try Fixture.make(), original = f.request
    let artifact = try await f.stage(original, rpc: f.rpc)
    let exact = try H.concrete(original, root: f.ownership.toolsRoot)
    let bound = H.Execution(request: exact, artifact: artifact, rpc: f.rpc, authority: f.authority,
      execute: { _, _, _ in f.state.record("execute"); throw Rejection.unavailable },
      inspect: { _ in f.state.record("observe"); throw Rejection.unavailable })
    let changed = NativeRPCContext(caller: f.rpc.caller, ownerID: f.rpc.ownerID,
      requestID: f.rpc.requestID, origin: f.rpc.origin, capabilities: [])
    for substituted in [Optional<NativeRPCContext>.none, changed] {
      await H.$execution.withValue(bound) {
        await reject(expecting: { ($0 as? H.Failure) == .changed }) { _ = try await H.install(exact, artifact: artifact, rpc: substituted, lifetime: f.authority.lifetime) }
      }
    }
    XCTAssertFalse(f.state.read { $0.calls }.contains("execute"))
    try await f.dispose()
  }

}
