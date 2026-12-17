import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@MainActor
final class ArrivalB10ToolsTests: XCTestCase {
  private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var revision = "grant-one"
    private var restricted = false
    private var discovery: [String] = []
    private var actions: [NativeRPCContext] = []
    private var approvals: [BackendMCPTier] = []
    private var audits = 0
    let rpc = NativeRPCContext(caller: .page, ownerID: "original-approved-call", capabilities: ["projects.write"])
    func change() { lock.withLock { revision = "grant-two" } }
    func narrow() { lock.withLock { restricted = true } }
    func scope() -> BackendArrivalB10Scope {
      lock.withLock {
        .init(subject: "00000000-0000-4000-8000-000000000002", revision: revision, rpc: rpc,
          projects: restricted ? ["one-project"] : nil, folders: restricted ? ["/synthetic/project"] : nil,
          providers: restricted ? [] : nil)
      }
    }
    func read(_ id: String, rpc: NativeRPCContext) -> NativeRPCValue {
      lock.withLock {
        XCTAssertEqual(rpc.requestID, self.rpc.requestID)
        discovery.append(id)
        return .object([.init("source", .string("synthetic-discovery-seam"))])
      }
    }
    func act(_ context: NativeRPCContext) { lock.withLock { actions.append(context) } }
    func approve(_ tier: BackendMCPTier) { lock.withLock { approvals.append(tier) } }
    func audit() { lock.withLock { audits += 1 } }
    var snapshot: (reads: [String], actions: [NativeRPCContext], approvals: [BackendMCPTier], audits: Int) {
      lock.withLock { (discovery, actions, approvals, audits) }
    }
  }

  private func call(_ ids: Set<String>, cancellation: BackendMCPCancellation = .init()) -> BackendMCPCallContext {
    .init(sessionID: "", machineID: "", projectRoot: nil, attended: false,
      allowedTools: ids, allowedTiers: [.read, .act, .alter], cancellation: cancellation)
  }

  private func access(_ calls: Calls, approval: @escaping @Sendable () -> Void = {}) -> BackendDeckToolsAppAccess {
    .init(caller: { _ in .init(kind: .local) }, knownFolder: { _, path in path }, session: { _, _ in .null },
      runnableProject: { _, path in path }, rpc: { _ in calls.rpc },
      authorize: { _, _, _, tier, _, _ in calls.approve(tier); approval() },
      record: { _, _, _, _ in calls.audit() })
  }

  private func tools(_ calls: Calls, probe: ArrivalB10CompositionTests.ProgressProbe,
    owner: BackendArrivalW7Progress, approval: @escaping @Sendable () -> Void = {}) throws -> [BackendDeckToolsDefinition] {
    try owner.tools(access: access(calls, approval: approval), requireUnrestricted: { _ in try calls.scope().requireUnrestricted() },
      perform: { _, rpc in calls.act(rpc) }, callerScope: { _, _ in calls.scope() },
      discoveryRead: { id, rpc in calls.read(id, rpc: rpc) })
  }

  private func select(_ definitions: [BackendDeckToolsDefinition], _ id: String) throws -> BackendDeckToolsDefinition {
    try XCTUnwrap(definitions.first { $0.id == id })
  }

  func testCommonDiscoveryDelegatesOncePerIDWithoutProgressFetch() async throws {
    let calls = Calls(), probe = ArrivalB10CompositionTests.ProgressProbe(), owner = probe.owner()
    calls.narrow()
    let definitions = try tools(calls, probe: probe, owner: owner)
    for id in ["cloud.arrival.projects", "cloud.arrival.devices"] {
      let arguments = NativeRPCValue.object([])
      let result = try await select(definitions, id).handler(call([id]), arguments)
      XCTAssertEqual(result.structuredContent?["source"].string, "synthetic-discovery-seam")
      XCTAssertEqual(definitions.filter { $0.id == id }.count, 1)
    }
    XCTAssertEqual(calls.snapshot.reads, ["cloud.arrival.projects", "cloud.arrival.devices"])
    XCTAssertEqual(calls.snapshot.audits, 2)
    XCTAssertEqual(calls.snapshot.approvals, [.read, .read])
    XCTAssertEqual(probe.counts().0, 0)
    await owner.stop()
  }

  func testRestrictedStatusRefusesBeforeAnyUnscopedServiceRead() async throws {
    let calls = Calls(), probe = ArrivalB10CompositionTests.ProgressProbe(), owner = probe.owner()
    calls.narrow()
    let definition = try select(tools(calls, probe: probe, owner: owner), "cloud.arrival.status")
    do { _ = try await definition.handler(call([definition.id]), .object([])); XCTFail("D2 has no scoped totals") }
    catch { XCTAssertEqual((error as? NativeRPCError)?.code, "scope-unavailable") }
    XCTAssertEqual(probe.counts().0, 0)
    XCTAssertTrue(calls.snapshot.reads.isEmpty)
    await owner.stop()
  }

  func testGrantChangeAfterApprovalRefusesDiscoveryBeforeOwnerRead() async throws {
    let calls = Calls(), probe = ArrivalB10CompositionTests.ProgressProbe(), owner = probe.owner()
    let definition = try select(tools(calls, probe: probe, owner: owner, approval: { calls.change() }), "cloud.arrival.devices")
    do { _ = try await definition.handler(call([definition.id]), .object([])); XCTFail("Changed grant read data") }
    catch { XCTAssertEqual((error as? NativeRPCError)?.code, "scope-changed") }
    XCTAssertTrue(calls.snapshot.reads.isEmpty)
    await owner.stop()
  }

  func testApprovedActionReceivesTheOriginalRPC() async throws {
    let calls = Calls(), probe = ArrivalB10CompositionTests.ProgressProbe(), owner = probe.owner()
    let definition = try select(tools(calls, probe: probe, owner: owner), "cloud.arrival.retry")
    _ = try await definition.handler(call([definition.id]), .object([]))
    XCTAssertEqual(calls.snapshot.actions.first?.requestID, calls.rpc.requestID)
    XCTAssertEqual(calls.snapshot.actions.first?.ownerID, calls.rpc.ownerID)
    XCTAssertEqual(calls.snapshot.actions.first?.capabilities, calls.rpc.capabilities)
    XCTAssertEqual(calls.snapshot.approvals, [.act])
    await owner.stop()
  }

  func testChangedGrantCannotPerformAnApprovedAction() async throws {
    let calls = Calls(), probe = ArrivalB10CompositionTests.ProgressProbe(), owner = probe.owner()
    let definition = try select(tools(calls, probe: probe, owner: owner, approval: { calls.change() }), "cloud.arrival.retry")
    do { _ = try await definition.handler(call([definition.id]), .object([])); XCTFail("Changed grant mutated") }
    catch { XCTAssertEqual((error as? NativeRPCError)?.code, "scope-changed") }
    XCTAssertTrue(calls.snapshot.actions.isEmpty)
    await owner.stop()
  }

  func testCancellationAfterApprovalDoesNotReadOrAct() async throws {
    let calls = Calls(), probe = ArrivalB10CompositionTests.ProgressProbe(), owner = probe.owner()
    let cancellation = BackendMCPCancellation()
    let definitions = try tools(calls, probe: probe, owner: owner, approval: { cancellation.cancel() })
    let definition = try select(definitions, "cloud.arrival.devices")
    do { _ = try await definition.handler(call([definition.id], cancellation: cancellation), .object([])); XCTFail("Cancelled read") }
    catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertTrue(calls.snapshot.reads.isEmpty)
    await owner.stop()
  }

  func testToolCatalogueHasNoBinManualOrRunHereRoute() throws {
    let calls = Calls(), probe = ArrivalB10CompositionTests.ProgressProbe(), owner = probe.owner()
    let definitions = try tools(calls, probe: probe, owner: owner)
    XCTAssertTrue(Set(definitions.map(\.id)).isDisjoint(with: BackendCloudManagerTools.retiredIDs))
    XCTAssertFalse(definitions.contains { $0.id == "cloud.arrival.run_here" || $0.id.contains("bin") })
  }

  func testTrueSessionAttributionPreservesCapturedNamesAndGroup() throws {
    var session = BackendSessionMeta(id: "captured-session", input: .init(cwd: "/synthetic/project"),
      spawn: .init(provider: "codex", command: "no-process", args: [], path: "/nonexistent"))
    session.title = "Captured work"
    session.profileName = "Fixture seat"
    let group = UUID().uuidString.lowercased()
    let actor = try BackendArrivalB10CallerScope.actor(caller: .init(kind: .session, tiers: [.alter],
      sessionID: session.id), session: session, deviceID: "00000000-0000-4000-8000-000000000010", deviceName: "Fixture Mac", at: 42, group: group)
    XCTAssertEqual(actor.by, .ai)
    XCTAssertEqual(actor.session, "Captured work")
    XCTAssertEqual(actor.agent, "Fixture seat")
    XCTAssertEqual(actor.group, group)
    XCTAssertEqual(actor.at, 42)
  }

  func testKeyHootAndMissingSessionCannotFabricateAttribution() {
    // Three expanded cases; no extra approval is a substitute for missing attribution.
    for caller in [BackendDeckCoreSecurityCaller(kind: .key, tiers: [.alter], keyID: "key"),
      .local, .init(kind: .session, tiers: [.alter], sessionID: "missing")] {
      XCTAssertThrowsError(try BackendArrivalB10CallerScope.actor(caller: caller, session: nil,
        deviceID: "00000000-0000-4000-8000-000000000010", deviceName: "Fixture Mac", at: 42, group: UUID().uuidString.lowercased())) { error in
        XCTAssertEqual((error as? NativeRPCError)?.code, "attribution-unavailable")
      }
    }
  }

  func testGrantRevisionReflectsCurrentFoldersAndLimits() throws {
    let native = call(["cloud.arrival.status"])
    func revision(_ caller: BackendDeckCoreSecurityCaller, limits: NativeRPCValue = .object([])) throws -> String {
      try BackendArrivalB10CallerScope.revision(identity: "serving-registration", caller: caller,
        tools: native.allowedTools, native: native, limits: limits)
    }
    let one = BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read], keyID: "key", folders: ["/one"])
    let two = BackendDeckCoreSecurityCaller(kind: .key, tiers: [.read], keyID: "key", folders: ["/two"])
    XCTAssertEqual(try revision(one), try revision(one))
    XCTAssertNotEqual(try revision(one), try revision(two))
    XCTAssertNotEqual(try revision(one), try revision(one, limits: .object([.init("providers", .array([.string("codex")]))])))
  }

  func testRealRootMCPRegistrationUsesOneOwnerForAllTwentyOneProviderSeams() async throws {
    let f = try await ArrivalB10CompositionTests.Fixture()
    addTeardownBlock { try await f.close() }
    let routes = await f.context.shared.engine.routes
    for kind in ArrivalB10CompositionTests.kinds {
      try await routes.attach(.init(id: "provider." + kind, sourceKinds: [kind],
        source: ArrivalB10CompositionTests.Provider(complete: true), tools: { _ in
          let id = "fixture." + kind + ".read"
          let spec = try BackendMCPTool(id: id, wireName: id.replacingOccurrences(of: ".", with: "_"),
            description: "Read synthetic owner facts.", inputSchema: .object([.init("type", .string("object")),
              .init("properties", .object([])), .init("additionalProperties", .bool(false))]), tier: .read)
          return [.init(spec: spec, title: "Read fixture") { _, _ in .value(.null) }]
        }))
    }
    let attachment = try await TDArrivalW9ToolsFactory.make(f.context)
    try await attachment.start(); try await attachment.start()
    let ids = try await f.root.mcp.catalogue().map(\.id)
    XCTAssertEqual(ids.count, 21)
    XCTAssertEqual(Set(ids).count, 21)
    XCTAssertEqual(f.production.joins.liveMetadata().count, 21)
    XCTAssertNil(attachment.manual)
    await attachment.stop()
    let after = try await f.root.mcp.catalogue()
    XCTAssertTrue(after.isEmpty)
  }

  func testOldRegistrationStopCannotClearAnotherAccountContribution() async throws {
    let f = try await ArrivalB10CompositionTests.Fixture()
    addTeardownBlock { try await f.close() }
    let calls = Calls()
    let definition = try select(tools(calls, probe: .init(), owner: ArrivalB10CompositionTests.ProgressProbe().owner()), "cloud.arrival.status")
    let one = BackendArrivalW9Tools(ownerID: "old-account", server: f.root.mcp, access: access(calls),
      lifetime: .init(), check: {}, definitions: { _ in [definition] }, catalogue: { _ in }, detach: {})
    try await one.start()
    let other = try BackendMCPTool(id: "fixture.new.read", wireName: "fixture_new_read", description: "New account read.",
      inputSchema: .object([]), tier: .read)
    let handler: BackendNativeMCPServer.Handler = { _, _ in .value(.null) }
    try await f.root.mcp.replaceTools(ownerID: "new-account", tools: [(other, handler)])
    await one.stop()
    let ids = try await f.root.mcp.catalogue().map(\.id)
    XCTAssertEqual(ids, [other.id])
  }

  func testCatalogueRefreshKeepsActualCallerTableAndOriginalRPCTicket() async throws {
    let f = try await ArrivalB10CompositionTests.Fixture()
    addTeardownBlock { try await f.close() }
    let joins = f.production.joins, context = f.context
    let table = BackendDeckCoreSecurityCallerTable(), cancellation = BackendMCPCancellation()
    let native = call(["fixture.scope.read"], cancellation: cancellation)
    let grant = BackendDeckCoreSecurityGrant(identity: "actual-fixture-registration", attended: false,
      tools: native.allowedTools, cancellation: cancellation, caller: { .local })
    let token = String(repeating: "a", count: 64)
    let registration = try await table.set(token: token, grant: grant)
    let found = await table.match(authorization: "Bearer " + token)
    let matched = try XCTUnwrap(found)
    let core = BackendDeckCoreSecurityCallContext(native: native, caller: .local, callID: UUID().uuidString,
      attended: false, granted: native.allowedTools, sessionLimits: .object([]), now: { 42 },
      startedByCopilot: { _ in false }, noteStarted: { _ in })
    try await joins.authenticated(grant: matched, cancellation: cancellation) {
      do {
        _ = try await joins.invokeNative(tool: "fixture.scope.read", handler: { native, args in
          let before = try await NativeArrivalB10Bindings.callerScope(context, call: native, arguments: args)
          try joins.replaceContributions(owner: "catalogue-refresh", [])
          let after = try await NativeArrivalB10Bindings.callerScope(context, call: native, arguments: args)
          try before.requireSame(after)
          XCTAssertEqual(before.rpc.requestID, after.rpc.requestID)
          return .value(.null)
        }, arguments: .object([]), context: core)
      } catch { XCTFail("Actual authority/table projection refused: \(error)") }
    }
    let size = await table.size(), retained = await table.match(authorization: token)
    XCTAssertEqual(size, 1)
    XCTAssertNotNil(retained)
    _ = await table.revoke(registration)
  }

  func testMissingServingGrantIsUnavailableRatherThanUnrestricted() async throws {
    let f = try await ArrivalB10CompositionTests.Fixture()
    addTeardownBlock { try await f.close() }
    do { _ = try await NativeArrivalB10Bindings.callerScope(f.context, call: call(["cloud.arrival.status"]), arguments: .object([]))
      XCTFail("No serving grant became unrestricted")
    } catch { XCTAssertTrue(error is BackendSessionFailure || error is NativeRPCError) }
  }

  func testFailedRegistrationRemovesOnlyItsOwnCatalogueContribution() async throws {
    let f = try await ArrivalB10CompositionTests.Fixture()
    addTeardownBlock { try await f.close() }
    let calls = Calls(), joins = f.production.joins
    let spec = try BackendMCPTool(id: "fixture.retained", wireName: "fixture_retained", description: "Retained read.",
      inputSchema: .object([]), tier: .read)
    let definition = BackendDeckToolsDefinition(spec: spec, title: "Retained read") { _, _ in .value(.null) }
    let bundle = try BackendDeckCoreCatalogueBundle(metadata: [definition.catalogueMetadata], policies: [joins.nativePolicy(definition)])
    try joins.replaceContributions(owner: "retained", [bundle], policiesWrapped: true)
    try await f.root.mcp.replaceTools(ownerID: "retained", tools: [(spec, definition.handler)])
    let failed = BackendArrivalW9Tools(ownerID: "failed-account", server: f.root.mcp, access: access(calls),
      lifetime: .init(), check: {}, definitions: { _ in [definition] },
      catalogue: { _ in try joins.replaceContributions(owner: "failed-account", [bundle], policiesWrapped: true) },
      detach: {
        do { try joins.replaceContributions(owner: "failed-account", [], policiesWrapped: true) }
        catch { XCTFail("Failed contribution could not be detached") }
      })
    do { try await failed.start(); XCTFail("Conflicting registration succeeded") }
    catch { XCTAssertTrue(error is NativeRPCError || error is BackendSessionFailure) }
    let ids = try await f.root.mcp.catalogue().map(\.id)
    XCTAssertEqual(ids, [spec.id])
    XCTAssertEqual(joins.liveMetadata().map { $0.tool.id }, [spec.id])
    await failed.stop()
  }

  private actor Drain {
    private var entered = false
    private var detached = false
    private var stopped = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var removal: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?
    func hold() async {
      entered = true
      arrival?.resume(); arrival = nil
      await withCheckedContinuation { release = $0 }
    }
    func waitForCall() async { if !entered { await withCheckedContinuation { arrival = $0 } } }
    func resetDetach() { detached = false }
    func noteDetach() { detached = true; removal?.resume(); removal = nil }
    func waitForDetach() async { if !detached { await withCheckedContinuation { removal = $0 } } }
    func finishOwnerWork() { release?.resume(); release = nil }
    func finishedStop() { stopped = true }
    func didStop() -> Bool { stopped }
  }

  func testStopCancelsAndDrainsThisRegistrationsOutstandingOwnerCall() async throws {
    let f = try await ArrivalB10CompositionTests.Fixture()
    addTeardownBlock { try await f.close() }
    let calls = Calls(), drain = Drain()
    let spec = try BackendMCPTool(id: "fixture.drained", wireName: "fixture_drained", description: "Read held fixture.",
      inputSchema: .object([.init("type", .string("object")), .init("properties", .object([])),
        .init("additionalProperties", .bool(false))]), tier: .read)
    let definition = BackendDeckToolsDefinition(spec: spec, title: "Read fixture") { _, _ in
      await drain.hold()
      return .value(.null)
    }
    let owner = BackendArrivalW9Tools(ownerID: "drained-account", server: f.root.mcp, access: access(calls),
      lifetime: .init(), check: {}, definitions: { _ in [definition] }, catalogue: { _ in }, detach: {},
      catalogueChanged: { await drain.noteDetach() })
    try await owner.start()
    await drain.resetDetach()
    let registered = await f.root.mcp.registrations()
    let handler = try XCTUnwrap(registered.first { $0.0.id == spec.id }?.1)
    let context = call([spec.id])
    let running = Task { try await handler(context, .object([])) }
    await drain.waitForCall()
    let stopping = Task { await owner.stop(); await drain.finishedStop() }
    // Wait for actual server removal, not a timing delay. A held owner still prevents a drained stop.
    await drain.waitForDetach()
    let early = await drain.didStop()
    XCTAssertFalse(early)
    await drain.finishOwnerWork()
    switch await running.result {
    case .success: XCTFail("The cancelled owner call returned success")
    case .failure(let error): XCTAssertTrue(error is CancellationError)
    }
    await stopping.value
    let finished = await drain.didStop()
    XCTAssertTrue(finished)
  }

  func testHelperProofUsesTheExistingServingValidatorWithoutNewHostChannels() async throws {
    let caller = BackendDeckCoreSecurityCaller(kind: .session, tiers: [.read], sessionID: "helper-session", machineID: "",
      projectRoot: "/synthetic/project")
    let cancellation = BackendMCPCancellation(), id = "fixture.helper.read"
    let native = BackendMCPCallContext(sessionID: "helper-session", machineID: "", projectRoot: caller.projectRoot,
      attended: false, allowedTools: [id], allowedTiers: [.read], cancellation: cancellation)
    let proof = BackendDeckCoreRelaySessionProof(caller: caller, tools: [id], tool: id, arguments: .object([]),
      cancellation: cancellation, attended: false, agentProfileID: nil, refresh: { caller })
    var context = BackendDeckCoreSecurityCallContext(native: native, caller: caller, callID: UUID().uuidString,
      attended: false, granted: [id], sessionLimits: .object([]), now: { 42 },
      startedByCopilot: { _ in false }, noteStarted: { _ in })
    try proof.claim(callID: context.callID, caller: caller, native: native, granted: [id], tool: id, arguments: .object([]))
    context.relaySessionProof = proof
    let live = try await BackendToolUseRestrictions.authenticatedSessionCaller(context, endpoint: nil)
    XCTAssertEqual(live.sessionID, caller.sessionID)
    cancellation.cancel()
    do { _ = try await BackendToolUseRestrictions.authenticatedSessionCaller(context, endpoint: nil)
      XCTFail("Revoked helper proof still admitted")
    } catch { XCTAssertTrue(error is BackendDeckCoreSecurityRefusal) }
  }


  func testProgressQueryIsNotSilentlyIgnoredByTheDiscoverySeam() async throws {
    let calls = Calls(), probe = ArrivalB10CompositionTests.ProgressProbe(), owner = probe.owner()
    let definition = try select(tools(calls, probe: probe, owner: owner), "cloud.arrival.projects")
    do { _ = try await definition.handler(call([definition.id]), .object([.init("kind", .string("code"))]))
      XCTFail("A progress query became an unfiltered discovery read")
    } catch { XCTAssertTrue(error is NativeRPCError) }
    XCTAssertTrue(calls.snapshot.reads.isEmpty)
    await owner.stop()
  }


  func testScopeRecheckRejectsProjectProviderAndRPCTicketSubstitution() {
    let calls = Calls(), original = calls.scope()
    // Three expanded cases, each preserving the revision while substituting one authority surface.
    let substitutions = [
      BackendArrivalB10Scope(subject: original.subject, revision: original.revision, rpc: original.rpc,
        projects: ["another-project"], folders: nil, providers: nil),
      .init(subject: original.subject, revision: original.revision, rpc: original.rpc,
        projects: nil, folders: nil, providers: ["codex"]),
      .init(subject: original.subject, revision: original.revision,
        rpc: NativeRPCContext(caller: .nativeApp, ownerID: "substituted-ui"), projects: nil, folders: nil, providers: nil)
    ]
    for scope in substitutions {
      XCTAssertThrowsError(try original.requireSame(scope)) { error in
        XCTAssertEqual((error as? NativeRPCError)?.code, "scope-changed")
      }
    }
  }

}
