import Foundation
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

/// Synthetic owners only. No filesystem, credential, process, host or receiver is opened.
@Suite(.serialized)
final class ArrivalW6BackgroundTests: @unchecked Sendable {
  private static let root = "10000000-0000-4000-8000-000000000001"
  private static let device = "20000000-0000-4000-8000-000000000001"
  private static let version = "30000000-0000-4000-8000-000000000001"
  private static let nextVersion = "30000000-0000-4000-8000-000000000002"

  private struct Options: Sendable {
    var ids: [String]? = ["project"]
    var scanFails = false
    var missingRoot = false
    var disposition: ArrivalLocalDisposition = .required
    var busy = false
    var toolAvailable = true
    var portsAvailable = true
    var uncertainStart = false
    var secretAvailable = true
    var foreignLease = false
  }

  private actor Gate {
    private var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?
    func pause() async {
      entered = true
      waiter?.resume()
      waiter = nil
      await withCheckedContinuation { release = $0 }
    }
    func waitForWriter() async {
      if entered { return }
      await withCheckedContinuation { waiter = $0 }
    }
    func open() {
      release?.resume()
      release = nil
    }
  }

  private actor State: BackendArrivalBackgroundLeasePort, BackendArrivalBackgroundExecutionPort {
    let options: Options
    let gate: Gate?
    let stream: AsyncStream<String>
    let continuation: AsyncStream<String>.Continuation
    var calls: [String] = []
    private var changeWaiter: CheckedContinuation<Void, Never>?
    var applied: [String] = []
    var invocations: [BackendArrivalBackgroundInvocation] = []
    var claims: [BackendArrivalBackgroundLease] = []
    var released: [BackendArrivalBackgroundLease] = []
    var accountToInvalidate: CloudArrivalWriteLifetime?
    init(_ options: Options, gate: Gate?) {
      self.options = options
      self.gate = gate
      let pair = AsyncStream<String>.makeStream()
      stream = pair.stream
      continuation = pair.continuation
    }
    func note(_ value: String) {
      calls.append(value)
      if value == "changed:servers" {
        changeWaiter?.resume()
        changeWaiter = nil
      }
    }
    func waitForChanged() async {
      if calls.contains("changed:servers") { return }
      await withCheckedContinuation { changeWaiter = $0 }
    }
    func ids() throws -> [String]? {
      calls.append("ids")
      if options.scanFails { throw ArrivalFailure.unavailable }
      return options.ids
    }
    func known() throws -> BackendArrivalDiscovery.KnownProjects {
      calls.append("projects")
      if options.scanFails { throw ArrivalFailure.unavailable }
      return .init(records: [.init(projectId: "project", name: "Registered", roots: [
        .init(rootId: ArrivalW6BackgroundTests.root, relativeName: "Registered")], lastWorkedAt: 0)],
        locations: [.init(projectId: "project", rootId: ArrivalW6BackgroundTests.root, path: "/fixture/registered")])
    }
    func canonical(_ path: String) -> String? {
      calls.append("canonical:" + path)
      return options.missingRoot ? nil : path
    }
    func servers() -> [BackendArrivalServer] {
      calls.append("servers")
      return [.init(serverId: "server", name: "Server", host: "example.invalid", port: 22,
        settings: CloudValue(.object([])), credentialRefs: ["safe-reference"])]
    }
    func devices() -> [BackendArrivalDevice] {
      calls.append("devices")
      return [.init(deviceId: ArrivalW6BackgroundTests.device, name: "Mac", platform: "macos", lastSeenAt: nil, role: "full")]
    }
    func changes() -> AsyncStream<String> {
      calls.append("subscribe")
      return stream
    }
    func detach() {
      calls.append("detach")
      continuation.finish()
    }
    func emit(_ kind: String) { continuation.yield(kind) }
    func setInvalidation(_ account: CloudArrivalWriteLifetime) { accountToInvalidate = account }
    func apply(_ entry: ArrivalEntry, bytes: Data, fence: BackendArrivalW6Background.Fence) async throws -> ArrivalPlacementReceipt {
      if let gate { await gate.pause() }
      try await fence.check()
      return try fence.withMutation {
        applied.append(entry.kind + ":" + entry.recordId)
        return .init(recordId: entry.recordId, versionId: entry.versionId,
          rawSha256: BackendCloudBrainMemoryHash.bytes(bytes))
      }
    }
    func claim(itemId: String, deviceId: String, requestId: String,
      definitionHash: String) throws -> BackendArrivalBackgroundClaim {
      calls.append("claim")
      if options.busy { return .busy }
      let lease = BackendArrivalBackgroundLease(leaseId: "lease", itemId: itemId,
        deviceId: options.foreignLease ? "someone-else" : deviceId, requestId: requestId, definitionHash: definitionHash)
      claims.append(lease)
      accountToInvalidate?.invalidate()
      return .acquired(lease)
    }
    func isCurrent(_ lease: BackendArrivalBackgroundLease) -> Bool {
      calls.append("current")
      return true
    }
    func release(_ lease: BackendArrivalBackgroundLease) { released.append(lease) }
    func executableAvailable(_ executable: String, cwd: String) -> Bool {
      calls.append("executable")
      return options.toolAvailable
    }
    func portsAvailable(_ ports: [Int]) -> Bool {
      calls.append("ports")
      return options.portsAvailable
    }
    func start(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLease) throws -> BackendArrivalBackgroundStart {
      // The raw execution port is observation-only on this path. The fenced launch closure must be used.
      throw ArrivalFailure.unavailable
    }
    func launch(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLease,
      fence: BackendArrivalW6Background.Fence) async throws -> BackendArrivalBackgroundStart {
      if let gate { await gate.pause() }
      try await fence.check()
      return try fence.withMutation {
        if options.uncertainStart { throw ArrivalFailure.unavailable }
        invocations.append(invocation)
        return .started(runId: "run")
      }
    }
  }

  private struct Fixture: Sendable {
    let state: State
    let account: CloudArrivalWriteLifetime
    let local: CloudArrivalWriteLifetime
    let discovery: BackendArrivalDiscovery
    let background: BackendArrivalBackground
    let owners: BackendArrivalW6Background.Owners
    let adapter: BackendArrivalW6Background
    let definition: BackendArrivalBackgroundDefinition
  }

  private func fixture(_ options: Options = Options(), gate: Gate? = nil) throws -> Fixture {
    let state = State(options, gate: gate)
    let account = CloudArrivalWriteLifetime(), local = CloudArrivalWriteLifetime()
    let fence = BackendArrivalW6Background.Fence(account: account, local: local, current: {})
    let discovery = try BackendArrivalW6Background.discovery(ports: .init(projects: { try await state.known() },
      sessionFolders: {
        await state.note("FORBIDDEN-session-folders")
        throw ArrivalFailure.unavailable
      },
      servers: { await state.servers() }, devices: { await state.devices() },
      canonicalDirectory: { await state.canonical($0) }, mappedDestination: { _, _ in "/fixture/mapped" }),
      home: URL(fileURLWithPath: "/fixture/home"), deck: URL(fileURLWithPath: "/fixture/deck"), occupied: { _ in false })
    let path = try PortablePath(anchor: .project, projectId: "project", rootId: Self.root)
    let paths = try BackendArrivalPaths(anchors: [.init(identity: path, localPath: "/fixture/registered")],
      inspect: { _ in .ordinary }, entries: { _ in [] }, tool: { _ in "/fixture/tools/python3" })
    let definition = try BackendArrivalBackgroundDefinition(itemId: "background", name: "Tunnel", platform: "macos",
      program: .init(toolId: "python3"), args: [.path(path), .literal("$(literal); '資料'")], cwd: path,
      env: ["TOKEN": .secretRef("safe-reference")], schedule: CloudValue(.string("existing-owner-metadata")), ports: [8092])
    let background = try BackendArrivalW6Background.background(deviceId: Self.device,
      ports: .init(definitions: {
        await state.note("definitions")
        return [definition]
      }, paths: { paths },
        authorize: { _ in
          await state.note("approval")
          return false
        },
        secret: { _ in
          await state.note("secret")
          return options.secretAvailable ? "synthetic-value" : nil
        },
        lease: state, execution: state, changed: { _ in await state.note("outcome") }), fence: fence,
      launch: { invocation, lease, fence in try await state.launch(invocation, lease: lease, fence: fence) })
    let owners = BackendArrivalW6Background.Owners(discovery: discovery, background: background,
      revision: { _ in .init(versionId: Self.version, parents: [], originDeviceId: Self.device, modifiedAt: 1, keyEpoch: 1) },
      projectIds: { try await state.ids() }, disposition: { _ in options.disposition },
      apply: { entry, bytes, fence in try await state.apply(entry, bytes: bytes, fence: fence) },
      manual: .init(owners: {
        await state.note("manual-owners")
        return [:]
      },
        contents: {
          await state.note("manual-contents")
          return []
        },
        open: { _, _ in
          await state.note("manual-open")
          return nil
        },
        useVersion: { _, _ in
          try fence.withMutation {}
          await state.note("manual-use")
        }),
      changes: { await state.changes() }, detach: {
        local.invalidate()
        await state.detach()
      })
    let adapter = BackendArrivalW6Background(owners: owners, lifetime: account,
      check: { try await fence.check() }, changed: { await state.note("changed:" + $0) })
    return .init(state: state, account: account, local: local, discovery: discovery,
      background: background, owners: owners, adapter: adapter, definition: definition)
  }

  private func entries(_ fixture: Fixture, kind: String) async throws -> [ArrivalEntry] {
    let snapshot = try await fixture.adapter.snapshot(projectId: nil, kind: kind)
    var entries: [ArrivalEntry] = []
    for try await entry in snapshot.entries { entries.append(entry) }
    return entries
  }
  private func entry<T: Encodable>(_ value: T, kind: String, id: String, version: String? = nil) throws -> ArrivalEntry {
    let bytes = try CloudWire.canonical(value)
    let payload = try JSONDecoder().decode(CloudValue.self, from: bytes)
    return try .init(kind: kind, recordId: id, projectId: kind == "projects" ? id : nil, rootId: nil,
      versionId: version ?? Self.version, parents: [], originDeviceId: Self.device, modifiedAt: 1,
      storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "td-arrival-definition-2",
      payload: payload, rawBytes: ArrivalCounter(Int64(bytes.count)),
      rawSha256: BackendCloudBrainMemoryHash.bytes(bytes), slices: [])
  }
  private func receipt(_ entry: ArrivalEntry) -> ArrivalPlacementReceipt {
    .init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)
  }
  private func place(_ entry: ArrivalEntry, on adapter: BackendArrivalW6Background) async throws {
    try await adapter.stage(entry: entry)
    let bytes = try CloudWire.canonical(entry.payload)
    try await adapter.write(entry: entry, offset: .zero, bytes: bytes)
    _ = try await adapter.verifyAndCommit(entry: entry)
  }
  private func access(_ state: State) -> BackendDeckToolsAppAccess {
    .init(caller: { _ in
      await state.note("caller")
      return .init(kind: .local)
    },
      knownFolder: { _, _ in throw ArrivalFailure.unavailable }, session: { _, _ in throw ArrivalFailure.unavailable },
      runnableProject: { _, _ in throw ArrivalFailure.unavailable },
      rpc: { _ in .init(caller: .nativeApp, ownerID: "w6-tests") },
      authorize: { _, _, _, _, _, _ in await state.note("authorize") },
      record: { _, _, _, _ in await state.note("audit") })
  }

  @Test @MainActor func runtimeFactoryUsesTheFrozenProtocolAndClassName() {
    #expect(NSClassFromString("TDArrivalW6BackgroundFactory") as? any NativeArrivalBackgroundFactory.Type != nil)
    let factories = NativeArrivalWave.factories { name in
      name == "TDArrivalW6BackgroundFactory" ? NSClassFromString(name) : nil
    }
    #expect(factories.count == 1)
  }

  @Test @MainActor func activeFactoryBindsAllFourKindsAndTheRegistryAuthority() async throws {
    let f = try fixture()
    let attachment = NativeArrivalW6BackgroundFactory.makeBound(f.owners, active: true, lifetime: f.account,
      check: {}, changed: { _ in })
    #expect(attachment.id == "w6")
    #expect(attachment.sourceKinds == ["projects", "servers", "devices", "background"])
    #expect(attachment.placementKinds == attachment.sourceKinds)
    #expect(attachment.manual != nil)
    #expect(try await attachment.projectIds() == ["project"])
    for kind in attachment.sourceKinds { #expect(try await entries(f, kind: kind).count == 1) }
    #expect(await f.state.invocations.isEmpty)
    await attachment.stop()
  }

  @Test @MainActor func disabledServiceDoesNotSubscribeReadOrDetachOwners() async throws {
    let f = try fixture()
    let a = NativeArrivalW6BackgroundFactory.makeBound(f.owners, active: false, lifetime: f.account, check: {}, changed: { _ in })
    try await a.start()
    try await a.event("connected")
    await a.stop()
    #expect(a.source == nil && a.placement == nil && a.manual == nil)
    #expect(try await a.projectIds() == nil)
    #expect(await f.state.calls.isEmpty)
  }

  @Test @MainActor func absentOwnersRemainInert() async throws {
    let a = NativeArrivalW6BackgroundFactory.makeBound(nil, active: true, lifetime: .init(), check: {}, changed: { _ in })
    #expect(a.sourceKinds.isEmpty && a.placementKinds.isEmpty)
    try await a.start()
    #expect(try await a.projectIds() == nil)
    await a.stop()
  }

  @Test func explicitZeroAndUnknownProjectListsStayDistinct() async throws {
    var zero = Options()
    zero.ids = []
    var unknown = Options()
    unknown.ids = nil
    #expect(try await fixture(zero).adapter.projectIds() == [])
    #expect(try await fixture(unknown).adapter.projectIds() == nil)
  }

  @Test func duplicateProjectIdsRefuseExhaustiveAuthority() async throws {
    var o = Options()
    o.ids = ["project", "project"]
    let f = try fixture(o)
    await #expect(throws: ArrivalFailure.invalidWire) { _ = try await f.adapter.projectIds() }
  }

  @Test func failedRegistryNeverBecomesAnEmptySuccessfulScan() async throws {
    var o = Options()
    o.scanFails = true
    let f = try fixture(o)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await f.adapter.projectIds() }
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await f.adapter.snapshot(projectId: nil, kind: "projects") }
    #expect(await f.state.applied.isEmpty)
  }

  @Test func unavailableRootKeepsKnownIdentityAndIncompleteCoverage() async throws {
    var o = Options()
    o.missingRoot = true
    let f = try fixture(o)
    let snapshot = try await f.adapter.snapshot(projectId: nil, kind: "projects")
    #expect(!snapshot.scanComplete)
    #expect(try await entries(f, kind: "projects").map(\.recordId) == ["project"])
    #expect(try await f.adapter.projectIds() == ["project"])
    #expect(await f.state.applied.isEmpty)
  }

  @Test func registeredProjectsHaveNoAgeCutoffOrSessionFolderDiscovery() async throws {
    let f = try fixture()
    let projects = try await f.discovery.projects()
    #expect(projects.records.first?.lastWorkedAt == 0)
    #expect(projects.recentFolders.isEmpty)
    #expect(projects.scanRoots == ["/fixture/registered"])
    #expect(await f.state.calls == ["projects", "canonical:/fixture/registered"])
    #expect(projects.owner(of: "/fixture/personal/file") == nil)
    #expect(projects.owner(of: "/fixture/bin/file") == nil)
  }

  @Test func canonicalLookupOnlyTouchesRegisteredExactPathsAndUsesMostSpecificRoot() async throws {
    let state = State(Options(), gate: nil)
    let records: [BackendArrivalProject] = [
      .init(projectId: "outer", name: "Outer", roots: [.init(rootId: Self.root, relativeName: "Outer")]),
      .init(projectId: "inner", name: "Inner", roots: [.init(rootId: Self.root, relativeName: "Inner")])]
    let discovery = try BackendArrivalW6Background.discovery(ports: .init(projects: {
      .init(records: records, locations: [
        .init(projectId: "outer", rootId: Self.root, path: "/fixture/alias"),
        .init(projectId: "inner", rootId: Self.root, path: "/fixture/work/nested")])
    }, sessionFolders: { throw ArrivalFailure.unavailable }, servers: { [] }, devices: { [] },
      canonicalDirectory: { path in
        await state.note(path)
        return path == "/fixture/alias" ? "/fixture/work" : path
      },
      mappedDestination: { _, _ in nil }), home: URL(fileURLWithPath: "/fixture/home"),
      deck: URL(fileURLWithPath: "/fixture/deck"), occupied: { _ in false })
    let projects = try await discovery.projects()
    #expect(projects.scanRoots == ["/fixture/work"])
    #expect(projects.owner(of: "/fixture/work/nested/file")?.projectId == "inner")
    #expect(await state.calls == ["/fixture/alias", "/fixture/work/nested"])
  }

  @Test func destinationUsesTheExistingLocalMappingWithoutAQuestion() async throws {
    let f = try fixture()
    let projects = try await f.discovery.projects()
    let project = try #require(projects.records.first)
    #expect(try await f.discovery.destination(project: project, rootId: Self.root) == "/fixture/mapped")
    #expect(await f.state.invocations.isEmpty)
  }

  @Test func sourceReadIsBoundedAndRejectsInvalidOffsets() async throws {
    let f = try fixture()
    let entry = try #require(try await entries(f, kind: "servers").first)
    let all = try CloudWire.canonical(entry.payload)
    #expect(try await f.adapter.read(entry: entry, offset: .zero, maximumBytes: 7) == all.prefix(7))
    #expect(try await f.adapter.read(entry: entry, offset: ArrivalCounter(Int64(all.count)), maximumBytes: 7).isEmpty)
    await #expect(throws: ArrivalFailure.invalidWire) { _ = try await f.adapter.read(entry: entry, offset: .zero, maximumBytes: 0) }
  }

  @Test func completePlacementCallsTheActualWriterWithVerifiedBytes() async throws {
    let f = try fixture()
    let entry = try #require(try await entries(f, kind: "servers").first)
    try await place(entry, on: f.adapter)
    #expect(await f.state.applied == ["servers:server"])
    #expect(await f.state.invocations.isEmpty)
  }

  @Test func incompleteOrOutOfOrderPlacementNeverCallsTheWriter() async throws {
    let f = try fixture()
    let entry = try #require(try await entries(f, kind: "servers").first)
    try await f.adapter.stage(entry: entry)
    await #expect(throws: ArrivalFailure.unavailable) { _ = try await f.adapter.verifyAndCommit(entry: entry) }
    await #expect(throws: ArrivalFailure.invalidWire) {
      try await f.adapter.write(entry: entry, offset: ArrivalCounter(1), bytes: Data([1]))
    }
    try await f.adapter.abandon(entry: entry)
    #expect(await f.state.applied.isEmpty)
  }

  @Test func kindsCanStageTheSameRecordIdWithoutOverwritingEachOther() async throws {
    let f = try fixture()
    let project = try entry(BackendArrivalProject(projectId: "same", name: "Same", roots: []), kind: "projects", id: "same")
    let device = try entry(BackendArrivalDevice(deviceId: "same", name: "Same", platform: "macos", lastSeenAt: nil, role: "full"), kind: "devices", id: "same")
    try await f.adapter.stage(entry: project)
    try await f.adapter.stage(entry: device)
    for entry in [project, device] {
      try await f.adapter.write(entry: entry, offset: .zero, bytes: CloudWire.canonical(entry.payload))
      _ = try await f.adapter.verifyAndCommit(entry: entry)
    }
    #expect(await f.state.applied == ["projects:same", "devices:same"])
  }

  @Test func localMarksAndKindOffPreventCaptureAndPlacement() async throws {
    // Three disposition values are assertions in this one test, not parameterized test invocations.
    for disposition in [ArrivalLocalDisposition.notOnThisDevice, .syncOff, .onlyOnThisDevice] {
      var o = Options()
      o.disposition = disposition
      let f = try fixture(o)
      #expect(try await entries(f, kind: "background").isEmpty)
      let entry = try entry(f.definition, kind: "background", id: "background")
      await #expect(throws: ArrivalFailure.unavailable) { try await f.adapter.stage(entry: entry) }
      try await f.adapter.acceptCatalog([entry], receipts: [receipt(entry)])
      #expect(await f.state.invocations.isEmpty)
    }
  }

  @Test func accountSwitchInsideTheActualWriterCancelsTheCommit() async throws {
    let gate = Gate(), f = try fixture(gate: gate)
    let entry = try #require(try await entries(f, kind: "servers").first)
    let task = Task { try await self.place(entry, on: f.adapter) }
    await gate.waitForWriter()
    f.account.invalidate()
    await gate.open()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await f.state.applied.isEmpty)
  }

  @Test func stopInsideTheActualWriterCancelsTheCommitAndDetachesOnce() async throws {
    let gate = Gate(), f = try fixture(gate: gate)
    let entry = try #require(try await entries(f, kind: "servers").first)
    let task = Task { try await self.place(entry, on: f.adapter) }
    await gate.waitForWriter()
    await f.adapter.stop()
    await gate.open()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await f.state.applied.isEmpty)
    #expect(await f.state.calls.filter { $0 == "detach" }.count == 1)
  }

  @Test func lazySnapshotCannotOutliveSignOut() async throws {
    let f = try fixture()
    let snapshot = try await f.adapter.snapshot(projectId: nil, kind: "devices")
    f.account.invalidate()
    await #expect(throws: CancellationError.self) {
      for try await _ in snapshot.entries { Issue.record("A stale row escaped") }
    }
  }

  @Test func stopIsIdempotentAndAllPortsRefuseAfterDetach() async throws {
    let f = try fixture()
    try await f.adapter.start()
    await f.adapter.stop()
    await f.adapter.stop()
    await #expect(throws: CancellationError.self) { try await f.adapter.start() }
    await #expect(throws: CancellationError.self) { try await f.adapter.event("connected") }
    await #expect(throws: CancellationError.self) { _ = try await f.adapter.projectIds() }
    #expect(await f.state.calls.filter { $0 == "detach" }.count == 1)
    #expect(await f.state.released.isEmpty)
  }

  @Test func startSubscribesOnceWithoutCreatingAPumpOrLaunchingAnything() async throws {
    let f = try fixture()
    try await f.adapter.start()
    try await f.adapter.start()
    #expect(await f.state.calls == ["subscribe"])
    #expect(await f.state.invocations.isEmpty)
    await f.adapter.stop()
  }

  @Test func lifecycleRestoresAutomaticallyOnlyAfterAMatchingPlacementReceipt() async throws {
    let f = try fixture()
    let entry = try entry(f.definition, kind: "background", id: "background")
    try await f.adapter.acceptCatalog([entry], receipts: nil)
    #expect(await f.state.invocations.isEmpty)
    try await f.adapter.acceptCatalog([entry], receipts: [receipt(entry)])
    #expect(await f.state.invocations.count == 1)
    #expect(await f.state.calls.contains("approval") == false)
  }

  @Test func aSupersedingCatalogCannotRetryAnOldPlacedDefinition() async throws {
    var o = Options()
    o.busy = true
    let f = try fixture(o)
    let old = try entry(f.definition, kind: "background", id: "background")
    try await f.adapter.acceptCatalog([old], receipts: [receipt(old)])
    let before = await f.state.calls.filter { $0 == "claim" }.count
    let newer = try entry(f.definition, kind: "background", id: "background", version: Self.nextVersion)
    try await f.adapter.acceptCatalog([newer], receipts: nil)
    try await f.adapter.event("connected")
    #expect(await f.state.calls.filter { $0 == "claim" }.count == before)
    #expect(await f.state.invocations.isEmpty)
  }

  @Test func anotherComputersLeaseKeepsTheItemRunningThereWithoutAgeTakeover() async throws {
    var o = Options()
    o.busy = true
    let f = try fixture(o)
    let entry = try entry(f.definition, kind: "background", id: "background")
    try await f.adapter.acceptCatalog([entry], receipts: [receipt(entry)])
    try await f.adapter.event("devices")
    #expect(await f.state.invocations.isEmpty)
    #expect(await f.state.released.isEmpty)
    #expect(await f.state.calls.filter { $0 == "claim" }.count == 2)
  }

  @Test func processAndPortObservationsBlockBeforeClaimingOwnership() async throws {
    var tool = Options()
    tool.toolAvailable = false
    var port = Options()
    port.portsAvailable = false
    for options in [tool, port] {
      let f = try fixture(options)
      _ = try await f.background.restored(itemId: "background", requestId: Self.version)
      #expect(await f.state.claims.isEmpty)
      #expect(await f.state.invocations.isEmpty)
    }
  }

  @Test func portableArgumentsAndSafeSecretsReachOnlyTheExistingLaunchOwner() async throws {
    let f = try fixture()
    let outcome = try await f.background.restored(itemId: "background", requestId: Self.version)
    #expect(outcome == .running(runId: "run"))
    let invocation = try #require(await f.state.invocations.first)
    #expect(invocation.executable == "/fixture/tools/python3")
    #expect(invocation.arguments == ["/fixture/registered", "$(literal); '資料'"])
    #expect(invocation.environment == ["TOKEN": "synthetic-value"])
    #expect(invocation.ports == [8092])
    #expect(await f.state.calls.contains("approval") == false)
  }

  @Test func uncertainLaunchRetainsTheExistingLease() async throws {
    var o = Options()
    o.uncertainStart = true
    let f = try fixture(o)
    #expect(try await f.background.restored(itemId: "background", requestId: Self.version) == .waiting(.startUnconfirmed))
    #expect(await f.state.claims.count == 1)
    #expect(await f.state.released.isEmpty)
  }

  @Test func accountSwitchAfterClaimReleasesOnlyTheExactUnstartedReceipt() async throws {
    let f = try fixture()
    await f.state.setInvalidation(f.account)
    _ = try await f.background.restored(itemId: "background", requestId: Self.version)
    #expect(await f.state.invocations.isEmpty)
    let released = await f.state.released
    let claimed = await f.state.claims
    #expect(released == claimed)
  }

  @Test func contributedToolsUseCallerAuthorityAndNeverManualBinOrRunHere() async throws {
    let f = try fixture()
    let tools = try await f.adapter.attachment().tools(access(f.state))
    #expect(Set(tools.map(\.id)) == ["cloud.arrival.background", "cloud.arrival.servers"])
    let tool = try #require(tools.first { $0.id == "cloud.arrival.servers" })
    let context = BackendMCPCallContext(sessionID: "session", machineID: "machine", projectRoot: nil,
      attended: false, allowedTools: [tool.id], allowedTiers: [.read], cancellation: .init())
    let reply = try await tool.handler(context, .object([]))
    #expect(!reply.isError)
    #expect(reply.structuredContent?.compact.contains("safe-reference") == false)
    #expect(await f.state.calls.contains("caller"))
    #expect(await f.state.calls.contains("authorize"))
    #expect(await f.state.calls.contains("audit"))
    #expect(await f.state.calls.contains(where: { $0.hasPrefix("manual-") }) == false)
    #expect(await f.state.invocations.isEmpty)
  }

  @Test func manualContentsAndVersionsStayOnThePersonOnlyContribution() async throws {
    let f = try fixture()
    let manual = try #require(f.adapter.attachment().manual)
    _ = try await manual.owners()
    _ = try await manual.contents()
    _ = try await manual.open("item", nil)
    try await manual.useVersion("item", Self.version)
    #expect(await f.state.calls == ["manual-owners", "manual-contents", "manual-open", "manual-use"])
    await f.adapter.stop()
    await #expect(throws: CancellationError.self) { _ = try await manual.contents() }
  }

  @Test func sourceEventsForwardOnlyOwnedKindsAndStopDetachesTheSubscription() async throws {
    let f = try fixture()
    try await f.adapter.start()
    await f.state.emit("bin")
    await f.state.emit("servers")
    await f.state.waitForChanged()
    #expect(await f.state.calls.contains("changed:bin") == false)
    #expect(await f.state.calls.filter { $0 == "changed:servers" }.count == 1)
    await f.adapter.stop()
    await f.state.emit("servers")
    #expect(await f.state.calls.filter { $0 == "changed:servers" }.count == 1)
  }

  @Test func missingSafeCredentialWaitsWithoutClaimingOrAskingForANewSignIn() async throws {
    var o = Options()
    o.secretAvailable = false
    let f = try fixture(o)
    #expect(try await f.background.restored(itemId: "background", requestId: Self.version) == .waiting(.missingSecret))
    #expect(await f.state.claims.isEmpty)
    #expect(await f.state.invocations.isEmpty)
    #expect(await f.state.calls.contains("approval") == false)
  }

  @Test func foreignLeaseCannotAuthorizeLaunchOrReleaseAnotherComputer() async throws {
    var o = Options()
    o.foreignLease = true
    let f = try fixture(o)
    #expect(try await f.background.restored(itemId: "background", requestId: Self.version) == .waiting(.leaseLost))
    #expect(await f.state.invocations.isEmpty)
    #expect(await f.state.released.isEmpty)
    #expect(await f.state.calls.contains("current") == false)
  }

  @Test func callerWithoutAGrantOrWithCancellationCannotReadTheRegistry() async throws {
    let f = try fixture()
    let tool = try #require(try await f.adapter.tools(access: access(f.state)).first)
    let denied = BackendMCPCallContext(sessionID: "session", machineID: "machine", projectRoot: nil,
      attended: true, allowedTools: [], allowedTiers: [.read], cancellation: .init())
    await #expect(throws: CancellationError.self) { _ = try await tool.handler(denied, .object([])) }
    let cancellation = BackendMCPCancellation()
    cancellation.cancel()
    let cancelled = BackendMCPCallContext(sessionID: "session", machineID: "machine", projectRoot: nil,
      attended: true, allowedTools: [tool.id], allowedTiers: [.read], cancellation: cancellation)
    await #expect(throws: CancellationError.self) { _ = try await tool.handler(cancelled, .object([])) }
    #expect(await f.state.calls.isEmpty)
  }

  @Test func accountSwitchInsideTheLaunchOwnerPreventsSpawn() async throws {
    let gate = Gate(), f = try fixture(gate: gate)
    let task = Task { try await f.background.restored(itemId: "background", requestId: Self.version) }
    await gate.waitForWriter()
    f.account.invalidate()
    await gate.open()
    _ = try await task.value
    #expect(await f.state.invocations.isEmpty)
    // An uncertain start never releases a potentially live claim, even after cancellation.
    #expect(await f.state.released.isEmpty)
  }

  @Test func wrongReceiptCannotUnlockRestorationAndMissingCatalogDropsRetryState() async throws {
    var o = Options()
    o.busy = true
    let f = try fixture(o)
    let entry = try entry(f.definition, kind: "background", id: "background")
    let wrong = ArrivalPlacementReceipt(recordId: entry.recordId, versionId: Self.nextVersion, rawSha256: entry.rawSha256)
    try await f.adapter.acceptCatalog([entry], receipts: [wrong])
    #expect(await f.state.calls.contains("claim") == false)
    try await f.adapter.acceptCatalog([entry], receipts: [receipt(entry)])
    let before = await f.state.calls.filter { $0 == "claim" }.count
    try await f.adapter.acceptCatalog([], receipts: nil)
    try await f.adapter.event("connected")
    #expect(await f.state.calls.filter { $0 == "claim" }.count == before)
  }

}
