import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Write-only wave: synthetic owners only. No listening socket, account, provider or Bin port.
final class ArrivalW9ToolsTests: XCTestCase {
  private actor Latch {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var deadline: Task<Void, Never>?
    func wait() async {
      if released { return }
      await withCheckedContinuation { continuation in
        waiters.append(continuation)
        if deadline == nil {
          deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            await self?.timedOut()
          }
        }
      }
    }
    private func timedOut() {
      XCTFail("Synthetic coordination did not reach its expected point")
      release()
    }
    func release() {
      released = true
      deadline?.cancel()
      deadline = nil
      let pending = waiters
      waiters.removeAll()
      for waiter in pending { waiter.resume() }
    }
  }

  private actor Probe {
    var current = true
    var permitted = true
    var revision = "one"
    var events: [String] = []
    var approvals: [(BackendMCPTier, Bool)] = []
    var receivedRPC: NativeRPCContext?
    var writerLifetime: CloudArrivalWriteLifetime?
    let rpc = NativeRPCContext(caller: .page, ownerID: "synthetic-core-call", capabilities: ["projects.write"])
    func note(_ event: String) { events.append(event) }
    func accountChanged() { current = false }
    func changeScope() { revision = "two" }
    func revoke() { permitted = false }
    func scope(_ path: String) throws -> String {
      events.append("scope")
      guard permitted, path == "/synthetic/project" else {
        throw NativeRPCError(code: "not-granted", message: "Outside the synthetic project.")
      }
      return revision
    }
    func authorize(_ tier: BackendMCPTier, _ owner: Bool) {
      events.append("consent")
      approvals.append((tier, owner))
    }
    func read() -> NativeRPCValue {
      events.append("read")
      return .object([.init("bytes", .string("9007199254740993")),
        .init("notHereBytes", .string("7")), .init("verified", .bool(false)),
        .init("state", .string("waiting"))])
    }
    func commit(_ context: NativeRPCContext) throws {
      try CloudArrivalWriteLifetime.withCurrentMutation {
        events.append("commit")
        receivedRPC = context
        writerLifetime = CloudArrivalWriteLifetime.current
      }
    }
  }

  private final class Catalogue: @unchecked Sendable {
    private let lock = NSLock()
    private var installed: [BackendDeckToolsDefinition] = []
    private var removals = 0
    private let fail: Bool
    private let onDetach: @Sendable () -> Void
    init(fail: Bool = false, onDetach: @escaping @Sendable () -> Void = {}) {
      self.fail = fail
      self.onDetach = onDetach
    }
    func replace(_ definitions: [BackendDeckToolsDefinition]) throws {
      try lock.withLock {
        if fail { throw ArrivalFailure.unavailable }
        installed = definitions
      }
    }
    func detach() {
      lock.withLock { installed = []; removals += 1 }
      onDetach()
    }
    var ids: [String] { lock.withLock { installed.map(\.id).sorted() } }
    var detachCount: Int { lock.withLock { removals } }
  }

  private struct Fixture: Sendable {
    let server: BackendNativeMCPServer
    let lifetime: CloudArrivalWriteLifetime
    let probe: Probe
    let catalogue: Catalogue
    let owner: BackendArrivalW9Tools
    init(ids: [String] = ["cloud.arrival.code.status", "cloud.arrival.background", "cloud.arrival.status", "cloud.arrival.retry"],
      failCatalogue: Bool = false,
      consent: @escaping @Sendable () async throws -> Void = {},
      beforeWrite: @escaping @Sendable () async throws -> Void = {},
      catalogueChanged: @escaping @Sendable (BackendNativeMCPServer, Catalogue) async throws -> Void = { _, _ in },
      onDetach: @escaping @Sendable () -> Void = {},
      definitions supplied: BackendArrivalW9Tools.Definitions? = nil) {
      let server = BackendNativeMCPServer(), lifetime = CloudArrivalWriteLifetime(), probe = Probe()
      let catalogue = Catalogue(fail: failCatalogue, onDetach: onDetach)
      let access = BackendDeckToolsAppAccess(caller: { _ in
        await probe.note("caller")
        guard await probe.permitted else { throw ArrivalFailure.unavailable }
        return .init(kind: .session, sessionID: "synthetic-session")
      }, knownFolder: { _, path in
        _ = try await probe.scope(path)
        return path
      }, session: { _, _ in .null }, runnableProject: { _, path in
        _ = try await probe.scope(path)
        return path
      }, rpc: { _ in
        await probe.note("rpc")
        return probe.rpc
      }, authorize: { _, _, _, tier, _, mustAnswer in
        await probe.authorize(tier, mustAnswer)
        try await consent()
      }, record: { _, _, _, _ in await probe.note("audit") })
      let definitions: BackendArrivalW9Tools.Definitions = supplied ?? { access in
        try ids.map { id in
          try ArrivalW9ToolsTests.definition(id, access: access, probe: probe, beforeWrite: beforeWrite)
        }
      }
      self.server = server
      self.lifetime = lifetime
      self.probe = probe
      self.catalogue = catalogue
      owner = BackendArrivalW9Tools(ownerID: "synthetic-w9", server: server, access: access,
        lifetime: lifetime, check: {
          guard await probe.current else { throw CancellationError() }
        }, definitions: definitions, catalogue: { try catalogue.replace($0) }, detach: { catalogue.detach() },
        catalogueChanged: { try await catalogueChanged(server, catalogue) })
    }
  }

  private static func definition(_ id: String, access: BackendDeckToolsAppAccess, probe: Probe,
    beforeWrite: @escaping @Sendable () async throws -> Void = {}) throws -> BackendDeckToolsDefinition {
    let write = ["cloud.arrival.retry", "cloud.delete"].contains(id)
    let spec = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"),
      description: "Synthetic scoped arrival owner.", inputSchema: .object([
        .init("type", .string("object")), .init("properties", .object([])),
        .init("additionalProperties", .bool(false))]), tier: write ? .act : .read)
    return .init(spec: spec, title: "Synthetic arrival", index: "Synthetic index", aliases: [id + ".alias"],
      audience: "synthetic-audience", keyIndex: "Synthetic key index", keyGrant: "synthetic-grant") { context, arguments in
      _ = try await access.caller(context)
      let path = try await access.knownFolder(context, context.projectRoot ?? "")
      let revision = try await probe.scope(path)
      try await access.authorize(context, id, arguments, spec.tier, "Synthetic arrival", false)
      guard try await probe.scope(path) == revision else {
        throw NativeRPCError(code: "scope-changed", message: "Synthetic scope changed.")
      }
      let result: NativeRPCValue
      if write {
        let rpc = try await access.rpc(context)
        try await beforeWrite()
        try await probe.commit(rpc)
        result = .object([.init("requested", .bool(true))])
      } else { result = await probe.read() }
      try await access.record(context, id, arguments, .object([.init("operation", .string(id))]))
      return .value(result)
    }
  }

  /// Models the serving caller table's exact grant projection without opening an HTTP listener.
  private func caller(_ ids: Set<String> = ["cloud.arrival.status", "cloud.arrival.retry"],
    tiers: Set<BackendMCPTier> = [.read, .act], root: String = "/synthetic/project",
    cancellation: BackendMCPCancellation = .init()) -> BackendMCPCallContext {
    let grant = BackendMCPCallerGrant(attended: false, allowedTools: ids, allowedTiers: tiers, projectRoot: root)
    return .init(sessionID: "synthetic-session", machineID: "synthetic-machine", projectRoot: grant.projectRoot,
      attended: grant.attended, allowedTools: grant.allowedTools, allowedTiers: grant.allowedTiers,
      cancellation: cancellation)
  }

  private func handler(_ fixture: Fixture, _ id: String) async throws -> BackendNativeMCPServer.Handler {
    let entries = await fixture.server.registrations()
    return try XCTUnwrap(entries.first { $0.0.id == id }?.1)
  }

  private func refused(cancellation: Bool = false, code: String? = nil,
    _ operation: () async throws -> Void) async {
    do { try await operation(); XCTFail("Expected a refusal") }
    catch {
      if cancellation { XCTAssertTrue(error is CancellationError) }
      if let code { XCTAssertEqual((error as? NativeRPCError)?.code, code) }
    }
  }

  @MainActor func testRuntimeFactoryIsDiscoverableWithTheFrozenProtocol() {
    let type = NSClassFromString("TDArrivalW9ToolsFactory") as? any NativeArrivalToolsFactory.Type
    XCTAssertNotNil(type)
    XCTAssertTrue(NativeArrivalWave.factories(discover: { $0 == "TDArrivalW9ToolsFactory" ? TDArrivalW9ToolsFactory.self : nil }).count == 1)
  }

  @MainActor func testOffServiceNeverConstructsAnOwner() async throws {
    let attachment = try TDArrivalW9ToolsFactory.attachment(enabled: false) {
      XCTFail("Off must not inspect owners")
      throw ArrivalFailure.unavailable
    }
    XCTAssertEqual(attachment.id, "w9")
    try await attachment.start()
    await attachment.stop()
    XCTAssertNil(attachment.source)
    XCTAssertNil(attachment.placement)
    XCTAssertNil(attachment.manual)
  }

  @MainActor func testMissingOwnersAreInert() async throws {
    let attachment = TDArrivalW9ToolsFactory.attachment(enabled: true) { nil }
    try await attachment.start()
    await attachment.stop()
    XCTAssertTrue(attachment.sourceKinds.isEmpty)
    XCTAssertTrue(attachment.placementKinds.isEmpty)
  }

  @MainActor func testActiveAttachmentRegistersOnceAndDetaches() async throws {
    let f = Fixture()
    let attachment = TDArrivalW9ToolsFactory.attachment(enabled: true) { f.owner }
    try await attachment.start()
    try await attachment.start()
    let ids = try await f.server.catalogue().map(\.id)
    XCTAssertEqual(ids, f.catalogue.ids)
    XCTAssertEqual(ids.count, 4)
    XCTAssertNil(attachment.manual)
    await attachment.stop()
    XCTAssertTrue(f.catalogue.ids.isEmpty)
    let remaining = await f.server.registrations()
    XCTAssertTrue(remaining.isEmpty)
  }

  func testRegistrationPreservesOtherOwners() async throws {
    let f = Fixture(), unrelated = try BackendMCPTool(id: "synthetic.other", wireName: "synthetic_other",
      description: "Unrelated", inputSchema: .object([]), tier: .read)
    try await f.server.replaceTools(ownerID: "other", tools: [(unrelated, { @Sendable context, _ in
      guard context.allowedTools.contains("synthetic.other"), !context.cancellation.isCancelled else {
        throw CancellationError()
      }
      return .value(.object([.init("granted", .bool(true))]))
    })])
    let existingCaller = caller([unrelated.id])
    try await f.owner.start()
    await f.owner.stop()
    let owner = await f.server.ownerOf(unrelated.id)
    XCTAssertEqual(owner, "other")
    let entries = await f.server.registrations()
    let call = try XCTUnwrap(entries.first { $0.0.id == unrelated.id }?.1)
    let reply = try await call(existingCaller, .object([]))
    XCTAssertEqual(reply.structuredContent?["granted"].bool, true)
    XCTAssertFalse(existingCaller.cancellation.isCancelled)
  }

  func testAllContributedFamiliesKeepTheirMetadata() async throws {
    let f = Fixture()
    try await f.owner.start()
    let entries = await f.server.registrations()
    XCTAssertEqual(Set(entries.map { $0.0.id }), Set(f.catalogue.ids))
    XCTAssertTrue(entries.allSatisfy { $0.0.title == "Synthetic arrival" && $0.0.implementation == .native })
    XCTAssertTrue(entries.allSatisfy { $0.0.index == "Synthetic index" && $0.0.aliases == [$0.0.id + ".alias"]
      && $0.0.audience == "synthetic-audience" && $0.0.keyIndex == "Synthetic key index" && $0.0.keyGrant == "synthetic-grant" })
    let owner = await f.server.ownerOf("cloud.arrival.code.status")
    XCTAssertEqual(owner, "synthetic-w9")
    await f.owner.stop()
  }

  func testWithdrawnAndBinDefinitionsAreExcluded() async throws {
    // 9 parameter cases: the seven existing retired IDs and both withdrawn manual-start IDs.
    let excluded = BackendCloudManagerTools.retiredIDs.union(["cloud.arrival.run_here", "cloud.arrival.background_start"])
    XCTAssertEqual(excluded.count, 9)
    for id in excluded.sorted() {
      let f = Fixture(ids: ["cloud.arrival.status", id])
      try await f.owner.start()
      XCTAssertEqual(f.catalogue.ids, ["cloud.arrival.status"], id)
      let entries = await f.server.registrations()
      XCTAssertEqual(entries.map { $0.0.id }, ["cloud.arrival.status"], id)
      await f.owner.stop()
    }
  }

  func testWithdrawnWireAliasCannotBypassExclusion() async throws {
    let f = Fixture(definitions: { _ in
      let spec = try BackendMCPTool(id: "synthetic.withdrawn", wireName: "cloud_arrival_run_here",
        description: "Withdrawn", inputSchema: .object([]), tier: .act)
      return [.init(spec: spec, title: "Withdrawn", aliases: ["cloud.bin"]) { _, _ in .value(.null) }]
    })
    try await f.owner.start()
    XCTAssertTrue(f.catalogue.ids.isEmpty)
    await f.owner.stop()
  }

  func testReadUsesScopeBeforeServiceAndKeepsExactTotals() async throws {
    let f = Fixture()
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.status")
    let reply = try await call(caller(), .object([]))
    XCTAssertEqual(reply.structuredContent?["bytes"].string, "9007199254740993")
    let events = await f.probe.events
    let scope = try XCTUnwrap(events.firstIndex(of: "scope")), read = try XCTUnwrap(events.firstIndex(of: "read"))
    XCTAssertLessThan(scope, read)
    let approvals = await f.probe.approvals
    XCTAssertEqual(approvals.count, 1)
    XCTAssertEqual(approvals.first?.0, .read)
    await f.owner.stop()
  }

  func testLocalAbsenceIsNotTurnedIntoArrivedBytes() async throws {
    let f = Fixture()
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.status")
    let reply = try await call(caller(), .object([]))
    XCTAssertEqual(reply.structuredContent?["notHereBytes"].string, "7")
    XCTAssertEqual(reply.structuredContent?["verified"].bool, false)
    XCTAssertEqual(reply.structuredContent?["state"].string, "waiting")
    await f.owner.stop()
  }

  func testDeniedGrantsNeverReachServiceOrApproval() async throws {
    // 3 parameter cases: no tool grant, wire-only foreign grant, missing effective tier.
    let contexts = [caller([]), caller(["synthetic_other"]), caller(tiers: [])]
    for context in contexts {
      let f = Fixture()
      try await f.owner.start()
      let call = try await handler(f, "cloud.arrival.status")
      await refused { _ = try await call(context, .object([])) }
      let events = await f.probe.events
      XCTAssertFalse(events.contains("read"))
      XCTAssertFalse(events.contains("consent"))
      await f.owner.stop()
    }
  }

  func testWireGrantKeepsExistingCallerAuthority() async throws {
    let f = Fixture()
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.status")
    _ = try await call(caller(["cloud_arrival_status"]), .object([]))
    let events = await f.probe.events
    XCTAssertTrue(events.contains("read"))
    await f.owner.stop()
  }

  func testOutsideProjectRefusesBeforeReadingTotals() async throws {
    let f = Fixture()
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.status")
    await refused { _ = try await call(caller(root: "/synthetic/outside"), .object([])) }
    let events = await f.probe.events
    XCTAssertFalse(events.contains("read"))
    XCTAssertFalse(events.contains("consent"))
    await f.owner.stop()
  }

  func testActionRetainsApprovedRPCTicketAndActualWriterLifetime() async throws {
    let f = Fixture()
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.retry")
    _ = try await call(caller(), .object([]))
    let original = f.probe.rpc, received = await f.probe.receivedRPC
    XCTAssertEqual(received?.requestID, original.requestID)
    XCTAssertEqual(received?.caller, .page)
    XCTAssertEqual(received?.capabilities, original.capabilities)
    let lifetime = await f.probe.writerLifetime
    XCTAssertTrue(lifetime === f.lifetime)
    let events = await f.probe.events
    XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "consent")), try XCTUnwrap(events.firstIndex(of: "rpc")))
    XCTAssertEqual(events.filter { $0 == "audit" }.count, 1)
    await f.owner.stop()
  }

  func testScopeChangeDuringApprovalPreventsAction() async throws {
    let entered = Latch(), release = Latch()
    let f = Fixture(consent: { await entered.release(); await release.wait() })
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.retry"), context = caller()
    let task = Task { try await call(context, .object([])) }
    await entered.wait()
    await f.probe.changeScope()
    await release.release()
    await refused(code: "scope-changed") { _ = try await task.value }
    let events = await f.probe.events
    XCTAssertFalse(events.contains("commit"))
    await f.owner.stop()
  }

  func testRevocationDuringApprovalPreventsAction() async throws {
    let entered = Latch(), release = Latch()
    let f = Fixture(consent: { await entered.release(); await release.wait() })
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.retry"), context = caller()
    let task = Task { try await call(context, .object([])) }
    await entered.wait()
    await f.probe.revoke()
    await release.release()
    await refused(code: "not-granted") { _ = try await task.value }
    let events = await f.probe.events
    XCTAssertFalse(events.contains("commit"))
    await f.owner.stop()
  }

  func testCallerCancellationDuringConsentPreventsAction() async throws {
    let entered = Latch(), release = Latch(), cancellation = BackendMCPCancellation()
    let f = Fixture(consent: { await entered.release(); await release.wait() })
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.retry"), context = caller(cancellation: cancellation)
    let task = Task { try await call(context, .object([])) }
    await entered.wait()
    cancellation.cancel()
    await release.release()
    await refused(cancellation: true) { _ = try await task.value }
    let events = await f.probe.events
    XCTAssertFalse(events.contains("commit"))
    await f.owner.stop()
  }

  func testAccountSwitchUnderActualWriterLeaseCancelsCommit() async throws {
    let entered = Latch(), release = Latch()
    let f = Fixture(beforeWrite: { await entered.release(); await release.wait() })
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.retry"), context = caller()
    let task = Task { try await call(context, .object([])) }
    await entered.wait()
    f.lifetime.invalidate()
    await f.probe.accountChanged()
    await release.release()
    await refused(cancellation: true) { _ = try await task.value }
    let events = await f.probe.events
    XCTAssertFalse(events.contains("commit"))
    XCTAssertFalse(events.contains("audit"))
    await f.owner.stop()
  }

  func testAuthorizedDeleteAddsNoQuestionOrBrake() async throws {
    let f = Fixture(ids: ["cloud.delete"])
    try await f.owner.start()
    let call = try await handler(f, "cloud.delete")
    _ = try await call(caller(["cloud.delete"]), .object([]))
    let approvals = await f.probe.approvals
    XCTAssertEqual(approvals.count, 1)
    XCTAssertEqual(approvals.first?.0, .act)
    XCTAssertEqual(approvals.first?.1, false)
    let events = await f.probe.events
    XCTAssertEqual(events.filter { $0 == "commit" }.count, 1)
    await f.owner.stop()
  }

  func testFailedAndIncompleteContributionsNeverRegisterPartialTools() async throws {
    // 3 parameter cases: unavailable owner, incomplete scan, malformed duplicate contribution.
    for failure in 0..<3 {
      let f = Fixture(definitions: { access in
        if failure == 0 { throw ArrivalFailure.unavailable }
        if failure == 1 { throw ArrivalFailure.invalidWire }
        let one = try Self.definition("cloud.arrival.status", access: access, probe: Probe())
        return [one, one]
      })
      await refused { try await f.owner.start() }
      let entries = await f.server.registrations()
      XCTAssertTrue(entries.isEmpty)
      XCTAssertTrue(f.catalogue.ids.isEmpty)
    }
  }

  func testCatalogueFailureRollsBackOnlyThisOwner() async throws {
    let f = Fixture(failCatalogue: true)
    await refused { try await f.owner.start() }
    let entries = await f.server.registrations()
    XCTAssertTrue(entries.isEmpty)
    XCTAssertEqual(f.catalogue.detachCount, 1)
  }

  func testMCPNameCollisionRollsBackCatalogueAndPreservesExistingTool() async throws {
    let f = Fixture(), existing = try BackendMCPTool(id: "cloud.arrival.status", wireName: "cloud_arrival_status",
      description: "Existing owner", inputSchema: .object([]), tier: .read)
    try await f.server.replaceTools(ownerID: "existing", tools: [(existing, { @Sendable _, _ in .value(.null) })])
    await refused { try await f.owner.start() }
    XCTAssertTrue(f.catalogue.ids.isEmpty)
    let owner = await f.server.ownerOf(existing.id)
    XCTAssertEqual(owner, "existing")
  }

  func testStopCancelsPendingApprovalAndCachedHandlers() async throws {
    let entered = Latch(), release = Latch()
    let f = Fixture(consent: { await entered.release(); await release.wait() })
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.retry"), context = caller()
    let task = Task { try await call(context, .object([])) }
    await entered.wait()
    await f.owner.stop()
    await release.release()
    await refused(cancellation: true) { _ = try await task.value }
    await refused(cancellation: true) { _ = try await call(caller(), .object([])) }
    let events = await f.probe.events
    XCTAssertFalse(events.contains("commit"))
  }

  func testStopDuringCollectionCannotRegisterAfterDetach() async throws {
    let entered = Latch(), release = Latch()
    let f = Fixture(definitions: { _ in
      await entered.release()
      await release.wait()
      return []
    })
    let task = Task { try await f.owner.start() }
    await entered.wait()
    await f.owner.stop()
    await release.release()
    await refused(cancellation: true) { try await task.value }
    let entries = await f.server.registrations()
    XCTAssertTrue(entries.isEmpty)
    XCTAssertTrue(f.catalogue.ids.isEmpty)
    XCTAssertEqual(f.catalogue.detachCount, 1)
  }

  func testStopIsIdempotentAndStartCannotReattach() async throws {
    let f = Fixture()
    try await f.owner.start()
    await f.owner.stop()
    await f.owner.stop()
    await refused(cancellation: true) { try await f.owner.start() }
    XCTAssertEqual(f.catalogue.detachCount, 1)
  }

  func testInvalidArgumentsNeverReachScopeOrAudit() async throws {
    let f = Fixture()
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.status")
    await refused { _ = try await call(caller(), .object([.init("outside", .bool(true))])) }
    let events = await f.probe.events
    XCTAssertTrue(events.isEmpty)
    await f.owner.stop()
  }

  @MainActor func testRoutesCollectOwnersWithoutRecursingIntoW9() async throws {
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw ArrivalFailure.unavailable },
      current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
    let routes = BackendArrivalComposition.Routes(records: records), probe = Probe()
    try await routes.attach(.init(id: "synthetic-code", tools: { access in
      [try Self.definition("cloud.arrival.code.status", access: access, probe: probe)]
    }))
    try await routes.attach(.init(id: "synthetic-background", tools: { access in
      [try Self.definition("cloud.arrival.background", access: access, probe: probe)]
    }))
    let f = Fixture(definitions: { try await routes.toolDefinitions(access: $0) })
    try await routes.attach(TDArrivalW9ToolsFactory.attachment(enabled: true) { f.owner })
    try await routes.start()
    XCTAssertEqual(f.catalogue.ids, ["cloud.arrival.background", "cloud.arrival.code.status"])
    await routes.stop()
    let entries = await f.server.registrations()
    XCTAssertTrue(entries.isEmpty)
  }

  func testActualCodeFactoryForwardsRPCThroughTheSingleActionRoute() async throws {
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw ArrivalFailure.unavailable },
      current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
    let routes = BackendArrivalComposition.Routes(records: records), probe = Probe()
    try await routes.attach(.init(id: "synthetic-action-owner", action: { action, context in
      guard action == .retry(kind: "code", projectId: "synthetic-project") else { return false }
      guard let context else { throw ArrivalFailure.unavailable }
      try await probe.commit(context)
      return true
    }))
    let f = Fixture(definitions: { access in
      try BackendArrivalCodeTools.definitions(access: access, ports: .init(scope: { context, _ in
        _ = try await access.knownFolder(context, context.projectRoot ?? "")
        return .init(account: "synthetic-account", keys: [.init(projectId: "synthetic-project",
          rootId: "synthetic-root", repoId: "synthetic-repository")], revision: "one")
      }, read: { _, _ in [] }, action: { context, _, _ in
        try await routes.perform(.retry(kind: "code", projectId: "synthetic-project"),
          context: try await access.rpc(context))
      }))
    })
    try await f.owner.start()
    XCTAssertEqual(Set(f.catalogue.ids), BackendArrivalCodeTools.allIDs)
    let call = try await handler(f, "cloud.arrival.code.retry")
    _ = try await call(caller(["cloud.arrival.code.retry"]), .object([.init("repository", .string("synthetic-repository"))]))
    let received = await probe.receivedRPC
    XCTAssertEqual(received?.requestID, f.probe.rpc.requestID)
    let approvals = await f.probe.approvals
    XCTAssertEqual(approvals.count, 1)
    XCTAssertEqual(approvals.first?.1, true, "The concrete code owner retains its existing approval rule")
    await f.owner.stop()
    await routes.stop()
  }

  func testCancelledCallerCannotEnterARegisteredHandler() async throws {
    let f = Fixture(), cancellation = BackendMCPCancellation()
    try await f.owner.start()
    let call = try await handler(f, "cloud.arrival.status")
    cancellation.cancel()
    await refused(cancellation: true) {
      _ = try await call(caller(cancellation: cancellation), .object([]))
    }
    let events = await f.probe.events
    XCTAssertTrue(events.isEmpty)
    await f.owner.stop()
  }

  func testRevokedAccountCannotCollectDefinitions() async throws {
    let f = Fixture()
    f.lifetime.invalidate()
    await refused(cancellation: true) { try await f.owner.start() }
    let entries = await f.server.registrations()
    XCTAssertTrue(entries.isEmpty)
    XCTAssertTrue(f.catalogue.ids.isEmpty)
    await f.owner.stop()
  }

  func testConcurrentStartsShareOneCollection() async throws {
    let entered = Latch(), release = Latch(), probe = Probe()
    let f = Fixture(definitions: { _ in
      await probe.note("collect")
      await entered.release()
      await release.wait()
      return []
    })
    let first = Task { try await f.owner.start() }
    await entered.wait()
    let second = Task { try await f.owner.start() }
    await release.release()
    try await first.value
    try await second.value
    let events = await probe.events
    XCTAssertEqual(events, ["collect"])
    await f.owner.stop()
  }

  func testServingWriterChecksBothLifetimesAtTheMutation() async throws {
    // 2 parameter cases: account revocation and W9 detachment.
    for accountRevoked in [true, false] {
      let server = BackendNativeMCPServer()
      let account = CloudArrivalWriteLifetime(), registration = CloudArrivalWriteLifetime()
      let spec = try BackendMCPTool(id: "synthetic.writer", wireName: "synthetic_writer",
        description: "Synthetic serving writer", inputSchema: .object([]), tier: .read)
      let definition = BackendDeckToolsDefinition(spec: spec, title: "Synthetic writer") { _, _ in .value(.null) }
      if accountRevoked { account.invalidate() } else { registration.invalidate() }
      await refused(cancellation: true) {
        try await server.arrivalW9Replace(ownerID: "synthetic-w9", definitions: [definition],
          lifetime: account, registrationLifetime: registration)
      }
      let entries = await server.registrations()
      XCTAssertTrue(entries.isEmpty)
    }
  }

  func testAccountChangeDuringCollectionCannotPublishTools() async throws {
    let entered = Latch(), release = Latch()
    let f = Fixture(definitions: { _ in
      await entered.release()
      await release.wait()
      return []
    })
    let task = Task { try await f.owner.start() }
    await entered.wait()
    await f.probe.accountChanged()
    await release.release()
    await refused(cancellation: true) { try await task.value }
    XCTAssertTrue(f.catalogue.ids.isEmpty)
    let entries = await f.server.registrations()
    XCTAssertTrue(entries.isEmpty)
  }

  func testActualProgressFactoryUsesApprovedRPCAndOmitsRunHere() async throws {
    let probe = Probe()
    let f = Fixture(definitions: { access in
      try BackendArrivalProgressTools.definitions(access: access, ports: .init(scope: { context, _ in
        _ = try await access.knownFolder(context, context.projectRoot ?? "")
        return .init()
      }, read: { _, _ in throw ArrivalFailure.unavailable }, action: { context, _, action in
        guard action == .providerSignIn(provider: "synthetic-provider") else { throw ArrivalFailure.unavailable }
        try await probe.commit(try await access.rpc(context))
      }))
    })
    try await f.owner.start()
    XCTAssertEqual(Set(f.catalogue.ids), BackendArrivalProgressTools.allIDs.subtracting(["cloud.arrival.run_here"]))
    let call = try await handler(f, "cloud.arrival.provider_sign_in")
    _ = try await call(caller(["cloud.arrival.provider_sign_in"]), .object([.init("provider", .string("synthetic-provider"))]))
    let received = await probe.receivedRPC
    XCTAssertEqual(received?.requestID, f.probe.rpc.requestID)
    let events = await f.probe.events
    XCTAssertEqual(events.filter { $0 == "audit" }.count, 1)
    await f.owner.stop()
  }

  func testHostCatalogueRefreshFollowsBothRegistrationAndDetach() async throws {
    let probe = Probe()
    let f = Fixture(catalogueChanged: { server, catalogue in
      let ids = await server.registrations().map { $0.0.id }.sorted()
      XCTAssertEqual(ids, catalogue.ids)
      await probe.note(ids.isEmpty ? "detached" : "registered")
    })
    try await f.owner.start()
    await f.owner.stop()
    let events = await probe.events
    XCTAssertEqual(events, ["registered", "detached"])
  }

  func testStopOrdersHostDetachAfterAnInFlightCatalogueRefresh() async throws {
    let entered = Latch(), release = Latch(), probe = Probe()
    let detached = XCTestExpectation(description: "The contribution was removed before releasing the old host refresh")
    let f = Fixture(catalogueChanged: { server, _ in
      let ids = await server.registrations().map { $0.0.id }
      if !ids.isEmpty {
        await entered.release()
        await release.wait()
      }
      await probe.note(ids.isEmpty ? "detached" : "registered")
    }, onDetach: { detached.fulfill() })
    let start = Task { try await f.owner.start() }
    await entered.wait()
    let stop = Task { await f.owner.stop() }
    let detachedResult = await XCTWaiter.fulfillment(of: [detached], timeout: 5)
    XCTAssertEqual(detachedResult, .completed)
    await release.release()
    await stop.value
    await refused(cancellation: true) { try await start.value }
    let events = await probe.events
    XCTAssertEqual(events.last, "detached")
    XCTAssertTrue(f.catalogue.ids.isEmpty)
  }
}
