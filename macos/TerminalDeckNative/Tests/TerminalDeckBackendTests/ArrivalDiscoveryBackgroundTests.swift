import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

@Suite("ArrivalDiscoveryBackgroundTests")
struct ArrivalDiscoveryBackgroundTests: Sendable {
  private let root = "10000000-0000-4000-8000-000000000001"
  private let nestedRoot = "10000000-0000-4000-8000-000000000002"
  private let request = "20000000-0000-4000-8000-000000000001"
  private let now: Int64 = 20_000_000_000

  private func portable(_ segments: [String] = []) throws -> PortablePath {
    try .init(anchor: .project, projectId: "project", rootId: root, segments: segments)
  }
  private func project(name: String = "Project", lastWorkedAt: Int64? = nil) -> BackendArrivalProject {
    .init(projectId: "project", name: name, roots: [.init(rootId: root, relativeName: "Project")], lastWorkedAt: lastWorkedAt)
  }
  private func discovery(known: BackendArrivalDiscovery.KnownProjects = .init(records: [], locations: []),
    folders: [BackendArrivalDiscovery.SessionFolder] = [],
    canonical: @escaping @Sendable (String) async throws -> String? = { $0 },
    mapped: @escaping @Sendable (String, String) async throws -> String? = { _, _ in nil },
    occupied: @escaping @Sendable (String) -> Bool = { _ in false }) throws -> BackendArrivalDiscovery {
    let clock = now
    return try .init(ports: .init(projects: { known }, sessionFolders: { folders }, servers: { [] }, devices: { [] },
      canonicalDirectory: canonical, mappedDestination: mapped),
      home: URL(fileURLWithPath: "/fixture/home"), deck: URL(fileURLWithPath: "/fixture/home/Deck"),
      now: { clock }, occupied: occupied)
  }
  private func paths(symlink: Bool = false) throws -> BackendArrivalPaths {
    try .init(anchors: [.init(identity: portable(), localPath: "/fixture/Riley's 資料 Project")],
      inspect: { path in symlink && path == "/fixture/Riley's 資料 Project/linked" ? .symbolicLink : .ordinary },
      entries: { _ in [] }, tool: { ref in
        guard ref.toolId == "python3" else { throw ArrivalPathFailure.missingTool }
        return "/fixture/Tools With Spaces/python3"
      })
  }
  private func definition(program: String = "python3", args: [PortableArg]? = nil,
    cwd: PortablePath? = nil, env: [String: BackendArrivalBackgroundDefinition.Environment] = [:]) throws -> BackendArrivalBackgroundDefinition {
    try .init(itemId: "tunnel", name: "Development tunnel", platform: "macos",
      program: .init(toolId: program, platformExecutable: "source-python3"),
      args: args ?? [.path(portable(["hooks", "guard.py"])), .literal("$(touch nope); 'quoted' 🚀")],
      cwd: cwd ?? portable(), env: env, ports: [8092])
  }
  private func background(device: String = "device-a", item: BackendArrivalBackgroundDefinition? = nil,
    lease: DiscoveryBackgroundLease = .init(), execution: DiscoveryBackgroundExecution = .init(),
    approval: DiscoveryBackgroundApproval = .init(), symlink: Bool = false,
    secret: @escaping @Sendable (String) async throws -> String? = { _ in nil }) throws -> BackendArrivalBackground {
    let captured = try item ?? definition()
    let projection = try paths(symlink: symlink)
    return try .init(deviceId: device, ports: .init(definitions: { [captured] }, paths: { projection },
      authorize: { await approval.authorize($0) }, secret: secret, lease: lease, execution: execution,
      changed: { _ in }))
  }

  @Test func ninetyDayBoundaryIsInclusiveAndDoesNotPromoteOrDropKnownProjects() async throws {
    let boundary = now - 90 * 24 * 60 * 60 * 1_000
    let old = project(lastWorkedAt: boundary - 1)
    let result = try await discovery(known: .init(records: [old], locations: [
      .init(projectId: old.projectId, rootId: root, path: "/fixture/old-project")]), folders: [
        .init(path: "/fixture/at-boundary", workedAt: boundary),
        .init(path: "/fixture/too-old", workedAt: boundary - 1),
        .init(path: "/fixture/today", workedAt: now),
        .init(path: "/fixture/future", workedAt: now + 1)
      ]).projects()
    #expect(result.recentFolders.map(\.path) == ["/fixture/at-boundary", "/fixture/today"])
    #expect(result.records == [old])
    #expect(result.scanRoots == ["/fixture/old-project"])
    #expect(result.scanComplete)
  }

  @Test func noArbitraryHomeSweepAndNoNestedOrAliasDuplicateWalk() async throws {
    let calls = DiscoveryBackgroundPaths()
    let second = BackendArrivalProject(projectId: "nested", name: "Nested", roots: [.init(rootId: nestedRoot, relativeName: "Nested")])
    let known = BackendArrivalDiscovery.KnownProjects(records: [project(), second], locations: [
      .init(projectId: "project", rootId: root, path: "/fixture/work"),
      .init(projectId: "nested", rootId: nestedRoot, path: "/fixture/work/nested")])
    let result = try await discovery(known: known, folders: [
      .init(path: "/fixture/home", workedAt: now), .init(path: "/", workedAt: now),
      .init(path: "/fixture/work/nested", workedAt: now), .init(path: "/fixture/work", workedAt: now - 1),
      .init(path: "/fixture/alias", workedAt: now)
    ], canonical: { path in
      await calls.record(path)
      return path == "/fixture/alias" ? "/fixture/work" : path
    }).projects()
    #expect(result.scanRoots == ["/fixture/work"])
    #expect(result.recentFolders == [.init(path: "/fixture/work", workedAt: now)])
    #expect(result.owner(of: "/fixture/work/nested/file")?.projectId == "nested")
    #expect(result.owner(of: "/fixture/work/file")?.projectId == "project")
    #expect(result.owner(of: "/fixture/work-sibling/file") == nil)
    #expect(await calls.values().allSatisfy { ["/fixture/work", "/fixture/work/nested", "/fixture/home", "/", "/fixture/alias"].contains($0) })
  }

  @Test func renameKeepsProjectAndRootIdentityAndMappedDestination() async throws {
    let before = project()
    let after = project(name: "Renamed")
    let first = try await discovery(known: .init(records: [before], locations: [
      .init(projectId: "project", rootId: root, path: "/fixture/before")])).projects()
    let secondPort = try discovery(known: .init(records: [after], locations: [
      .init(projectId: "project", rootId: root, path: "/fixture/after")]), mapped: { _, _ in "/fixture/after" })
    let second = try await secondPort.projects()
    #expect(first.records[0].projectId == second.records[0].projectId)
    #expect(first.records[0].roots == second.records[0].roots)
    #expect(try await secondPort.destination(project: after, rootId: root) == "/fixture/after")
    let wire = String(decoding: try CloudWire.canonical(second.records), as: UTF8.self)
    #expect(!wire.contains("/fixture"))
  }

  @Test func noFolderQuestionUsesDeterministicSharedDestinationAndSafeSibling() async throws {
    let port = try discovery(occupied: { !$0.hasSuffix("-2") })
    let one = try await port.destination(project: project(name: "資料 O'Brien"), rootId: root)
    let two = try await port.destination(project: project(name: "資料 O'Brien"), rootId: root)
    #expect(one == two)
    #expect(one.hasPrefix("/fixture/home/Deck/Projects/"))
    #expect(one.hasSuffix(root + "-2"))
  }

  @Test func missingOrUnmappedRootIsWaitingAndKeepsIdentity() async throws {
    let known = BackendArrivalDiscovery.KnownProjects(records: [project()], locations: [
      .init(projectId: "project", rootId: root, path: "/fixture/missing")])
    let missing = try await discovery(known: known, canonical: { _ in nil }).projects()
    #expect(missing.records == [project()])
    #expect(!missing.scanComplete)
    #expect(missing.scanRoots.isEmpty)
    #expect(missing.unavailableRoots.count == 1)
    let unmapped = try await discovery(known: .init(records: [project()], locations: [])).projects()
    #expect(!unmapped.scanComplete)
    #expect(unmapped.unavailableRoots.first?.rootId == root)
    let nested = BackendArrivalProject(projectId: "nested", name: "Nested", roots: [.init(rootId: nestedRoot, relativeName: "Nested")])
    let nestedMissing = try await discovery(known: .init(records: [project(), nested], locations: [
      .init(projectId: "project", rootId: root, path: "/fixture/work"),
      .init(projectId: "nested", rootId: nestedRoot, path: "/fixture/work/nested")]),
      canonical: { $0.hasSuffix("/nested") ? nil : $0 }).projects()
    #expect(nestedMissing.owner(of: "/fixture/work/nested/file") == nil)
    #expect(nestedMissing.owner(of: "/fixture/work/file")?.projectId == "project")
  }

  @Test func configuredHomeRootNeverBecomesBroadScanAuthority() async throws {
    let result = try await discovery(known: .init(records: [project()], locations: [
      .init(projectId: "project", rootId: root, path: "/fixture/home")])).projects()
    #expect(!result.scanComplete)
    #expect(result.scanRoots.isEmpty)
  }

  @Test func discoveryErrorsAreNotSuccessfulEmptyInventories() async throws {
    let port = try discovery(known: .init(records: [project()], locations: [
      .init(projectId: "project", rootId: root, path: "/fixture/failed")]), canonical: { _ in
        throw DiscoveryBackgroundFixtureFailure.unavailable
      })
    await #expect(throws: DiscoveryBackgroundFixtureFailure.unavailable) { try await port.projects() }
  }

  @Test func serverAndDeviceReadsReuseOwnersWithoutPrivateIdentityOrCredentials() async throws {
    let server = BackendArrivalServer(serverId: "server", name: "Development", host: "host.invalid", port: 22,
      settings: CloudValue(.object([])), credentialRefs: ["key-record"])
    let device = BackendArrivalDevice(deviceId: "device", name: "Computer", platform: "macos", lastSeenAt: 123, role: "peer")
    let port = try BackendArrivalDiscovery(ports: .init(projects: { .init(records: [], locations: []) }, sessionFolders: { [] },
      servers: { [server] }, devices: { [device] }, canonicalDirectory: { $0 }, mappedDestination: { _, _ in nil }),
      home: URL(fileURLWithPath: "/fixture/home"), deck: URL(fileURLWithPath: "/fixture/deck"), now: { 1 }, occupied: { _ in false })
    #expect(try await port.servers() == [server])
    #expect(try await port.devices() == [device])
    let answer = try await BackendArrivalBackgroundTools.discoveryReply(for: "cloud.arrival.devices", discovery: port)
    #expect(answer["devices"].elements?.count == 1)
    #expect(!answer.compact.contains("private"))
  }

  @Test func portableCapturePreservesDefinitionButNeverAutostartOrSourceCwd() throws {
    let result = try BackendArrivalBackground.capture(itemId: "launch-item", name: "Receiver", platform: "macos",
      program: .init(toolId: "python3"), args: [.path(portable(["receiver.py"]))],
      localCwd: "/fixture/Riley's 資料 Project", schedule: CloudValue(.object([.init("interval", .number(300))])),
      ports: [8092], paths: paths())
    #expect(!result.autostart)
    #expect(try result.cwd == portable())
    #expect(result.schedule != nil)
    #expect(!String(decoding: try CloudWire.canonical(result), as: UTF8.self).contains("/fixture"))
  }

  @Test func constructionAndSignInCaptureStartNothing() async throws {
    let lease = DiscoveryBackgroundLease()
    let execution = DiscoveryBackgroundExecution()
    let approval = DiscoveryBackgroundApproval()
    let owner = try background(lease: lease, execution: execution, approval: approval)
    // Composition can capture on sign-in, but no lifecycle event is a run action.
    let records = try await owner.capture()
    #expect(records.count == 1)
    #expect(!records[0].autostart)
    #expect(await lease.claims == 0)
    #expect(await execution.starts == 0)
    #expect(await approval.calls == 0)
  }

  @Test func approvedRunUsesLocalToolAndSpacedArgvWithoutShellSerialization() async throws {
    let execution = DiscoveryBackgroundExecution()
    let owner = try background(item: definition(env: ["WORK": .path(portable()), "TOKEN": .secretRef("secret-record")]),
      execution: execution, secret: { _ in "synthetic-token" })
    #expect(try await owner.runHere(itemId: "tunnel", requestId: request) == .running(runId: "run-1"))
    let invocation = try #require(await execution.last)
    #expect(invocation.executable == "/fixture/Tools With Spaces/python3")
    #expect(invocation.arguments == ["/fixture/Riley's 資料 Project/hooks/guard.py", "$(touch nope); 'quoted' 🚀"])
    #expect(invocation.cwd == "/fixture/Riley's 資料 Project")
    #expect(invocation.environment["WORK"] == invocation.cwd)
    #expect(invocation.environment["TOKEN"] == "synthetic-token")
    #expect(await execution.starts == 1)
  }

  @Test func crossDeviceLeaseCollisionStartsExactlyOneAndRetainsItsClaim() async throws {
    let lease = DiscoveryBackgroundLease()
    let execution = DiscoveryBackgroundExecution()
    let first = try background(device: "device-a", lease: lease, execution: execution)
    let second = try background(device: "device-b", lease: lease, execution: execution)
    #expect(try await first.runHere(itemId: "tunnel", requestId: request) == .running(runId: "run-1"))
    #expect(try await second.runHere(itemId: "tunnel", requestId: request) == .waiting(.alreadyRunning))
    #expect(await execution.starts == 1)
    #expect(await lease.releases == 0)
  }

  @Test func deniedApprovalCannotProbeClaimOrStart() async throws {
    let approval = DiscoveryBackgroundApproval(allowed: false)
    let lease = DiscoveryBackgroundLease()
    let execution = DiscoveryBackgroundExecution()
    let owner = try background(lease: lease, execution: execution, approval: approval)
    #expect(try await owner.runHere(itemId: "tunnel", requestId: request) == .waiting(.approvalRequired))
    #expect(await approval.calls == 1)
    #expect(await execution.probes == 0)
    #expect(await lease.claims == 0)
  }

  @Test func missingToolAndBusyPortDoNotAcquireLease() async throws {
    let lease = DiscoveryBackgroundLease()
    let missing = try background(item: definition(program: "absent"), lease: lease)
    #expect(try await missing.runHere(itemId: "tunnel", requestId: request) == .waiting(.missingTool))
    let execution = DiscoveryBackgroundExecution(portsFree: false)
    let busy = try background(lease: lease, execution: execution)
    #expect(try await busy.runHere(itemId: "tunnel", requestId: request) == .waiting(.portInUse))
    #expect(await lease.claims == 0)
    #expect(await execution.starts == 0)
  }

  @Test func lostLeaseCannotLaunch() async throws {
    let lease = DiscoveryBackgroundLease(current: false)
    let execution = DiscoveryBackgroundExecution()
    let owner = try background(lease: lease, execution: execution)
    #expect(try await owner.runHere(itemId: "tunnel", requestId: request) == .waiting(.leaseLost))
    #expect(await execution.starts == 0)
  }

  @Test func confirmedNoProcessReleasesButUncertainStartKeepsFencing() async throws {
    let failedLease = DiscoveryBackgroundLease()
    let failed = try background(lease: failedLease, execution: .init(mode: .notStarted))
    #expect(try await failed.runHere(itemId: "tunnel", requestId: request) == .waiting(.startFailed))
    #expect(await failedLease.releases == 1)
    let uncertainLease = DiscoveryBackgroundLease()
    let uncertain = try background(lease: uncertainLease, execution: .init(mode: .uncertain))
    #expect(try await uncertain.runHere(itemId: "tunnel", requestId: request) == .waiting(.startUnconfirmed))
    #expect(await uncertainLease.releases == 0)
  }

  @Test func releaseFailureIsVisibleAndForeignReceiptIsNeverReleased() async throws {
    let failed = try background(lease: .init(releaseFails: true), execution: .init(mode: .notStarted))
    #expect(try await failed.runHere(itemId: "tunnel", requestId: request) == .waiting(.releaseUnconfirmed))
    let foreignLease = DiscoveryBackgroundLease(foreign: true)
    let execution = DiscoveryBackgroundExecution()
    let foreign = try background(lease: foreignLease, execution: execution)
    #expect(try await foreign.runHere(itemId: "tunnel", requestId: request) == .waiting(.leaseLost))
    #expect(await foreignLease.releases == 0)
    #expect(await execution.starts == 0)
  }

  @Test func repeatedRequestUsesExecutionOwnersIdempotence() async throws {
    let execution = DiscoveryBackgroundExecution()
    let owner = try background(execution: execution)
    let first = try await owner.runHere(itemId: "tunnel", requestId: request)
    let second = try await owner.runHere(itemId: "tunnel", requestId: request)
    #expect(first == second)
    #expect(await execution.starts == 1)
  }

  @Test func unsafePathAndMissingSecretNeverStart() async throws {
    let execution = DiscoveryBackgroundExecution()
    let unsafe = try background(item: definition(args: [.path(portable(["linked", "run.py"]))]), execution: execution, symlink: true)
    #expect(try await unsafe.runHere(itemId: "tunnel", requestId: request) == .waiting(.unsafePath))
    let noSecret = try background(item: definition(env: ["TOKEN": .secretRef("missing")]), execution: execution)
    #expect(try await noSecret.runHere(itemId: "tunnel", requestId: request) == .waiting(.missingSecret))
    #expect(await execution.starts == 0)
  }

  @Test func restoredAutostartTrueAndInvalidPortsAreRefused() async throws {
    let original = try CloudWire.canonical(definition())
    let bad = Data(String(decoding: original, as: UTF8.self).replacingOccurrences(of: "\"autostart\":false", with: "\"autostart\":true").utf8)
    let imported = try JSONDecoder().decode(BackendArrivalBackgroundDefinition.self, from: bad)
    #expect(throws: BackendArrivalBackgroundFailure.invalidDefinition) { try imported.validate() }
    #expect(throws: BackendArrivalBackgroundFailure.invalidDefinition) {
      try BackendArrivalBackgroundDefinition(itemId: "bad", name: "Bad", platform: "macos", program: .init(toolId: "python3"),
        args: [], cwd: portable(), ports: [0, 8092])
    }
  }

  @Test func toolsReadFreelyAndRunUsesExistingMutationTier() throws {
    let specs = try BackendArrivalBackgroundTools.definitions()
    #expect(specs.count == 3)
    #expect(specs.first { $0.id == "cloud.arrival.background_start" }?.tier == .alter)
    #expect(specs.filter { $0.id != "cloud.arrival.background_start" }.allSatisfy { $0.tier == .read })
  }

  @Test func backgroundToolReadDoesNotReturnCommandEnvironmentOrResolveSecrets() async throws {
    let execution = DiscoveryBackgroundExecution()
    let owner = try background(item: definition(env: ["DO_NOT_SHOW": .literal("synthetic-sensitive-value")]), execution: execution,
      secret: { _ in throw DiscoveryBackgroundFixtureFailure.unavailable })
    let answer = try await BackendArrivalBackgroundTools.invoke("cloud.arrival.background", arguments: .object([]),
      discovery: discovery(), background: owner)
    #expect(answer["items"].elements?.count == 1)
    #expect(!answer.compact.contains("synthetic-sensitive-value"))
    #expect(!answer.compact.contains("guard.py"))
    #expect(await execution.starts == 0)
  }

  @Test func toolsRejectCallerApprovedFlagBeforeAnyMutation() async throws {
    let approval = DiscoveryBackgroundApproval()
    let owner = try background(approval: approval)
    let args = NativeRPCValue.object([.init("itemId", .string("tunnel")), .init("requestId", .string(request)), .init("approved", .bool(true))])
    await #expect(throws: BackendArrivalBackgroundFailure.invalidDefinition) {
      try await BackendArrivalBackgroundTools.invoke("cloud.arrival.background_start", arguments: args, discovery: discovery(), background: owner)
    }
    #expect(await approval.calls == 0)
  }

  @Test func definitionSourceUsesInjectedRevisionsAndVerifiableBoundedReads() async throws {
    let identity = root
    let source = try BackendArrivalDefinitionSource(discovery: discovery(), background: background(), revision: { record in
      #expect(record.kind == "background")
      #expect(record.recordId == "tunnel")
      return .init(versionId: identity, parents: [], originDeviceId: identity, modifiedAt: 100, keyEpoch: 1)
    })
    let snapshot = try await source.snapshot(projectId: nil, kind: "background")
    #expect(snapshot.scanComplete)
    var entries: [ArrivalEntry] = []
    for try await entry in snapshot.entries { entries.append(entry) }
    let entry = try #require(entries.first)
    #expect(entries.count == 1)
    #expect(entry.versionId == identity)
    #expect(entry.recordId == "tunnel")
    #expect(entry.storageClass == .brain)
    var bytes = Data()
    while Int64(bytes.count) < entry.rawBytes.value {
      let chunk = try await source.read(entry: entry, offset: ArrivalCounter(Int64(bytes.count)), maximumBytes: 7)
      try #require(!chunk.isEmpty)
      #expect(chunk.count <= 7)
      bytes.append(chunk)
    }
    #expect(BackendCloudBrainMemoryHash.bytes(bytes) == entry.rawSha256)
    #expect(try JSONDecoder().decode(BackendArrivalBackgroundDefinition.self, from: bytes).autostart == false)
  }

  @Test func definitionSourceKeepsMissingRootsUnknownAndRejectsRosterPublication() async throws {
    let identity = root
    let source = try BackendArrivalDefinitionSource(discovery: discovery(known: .init(records: [project()], locations: [])),
      background: background(), revision: { _ in
        .init(versionId: identity, parents: [], originDeviceId: identity, modifiedAt: 100, keyEpoch: 1)
      })
    let snapshot = try await source.snapshot(projectId: nil, kind: "projects")
    #expect(!snapshot.scanComplete)
    var count = 0
    for try await _ in snapshot.entries { count += 1 }
    #expect(count == 1)
    await #expect(throws: BackendArrivalDiscoveryFailure.invalidDefinition) {
      try await source.snapshot(projectId: nil, kind: "devices")
    }
  }

  @Test func cancelledToolCallDuringApprovalCannotStartOrClaim() async throws {
    let latch = DiscoveryBackgroundLatch()
    let lease = DiscoveryBackgroundLease()
    let execution = DiscoveryBackgroundExecution()
    let item = try definition()
    let projection = try paths()
    let background = try BackendArrivalBackground(deviceId: "device", ports: .init(definitions: { [item] },
      paths: { projection }, authorize: { _ in await latch.authorize() }, secret: { _ in nil },
      lease: lease, execution: execution, changed: { _ in }))
    let server = BackendNativeMCPServer()
    try await BackendArrivalBackgroundTools.register(on: server, ownerID: "fixture-arrival", discovery: discovery(), background: background)
    let registrations = await server.registrations()
    let run = try #require(registrations.first { $0.0.id == "cloud.arrival.background_start" })
    let cancellation = BackendMCPCancellation()
    let context = BackendMCPCallContext(sessionID: "fixture-session", machineID: "fixture-machine", projectRoot: nil,
      attended: true, allowedTools: ["cloud.arrival.background_start"], allowedTiers: [.alter], cancellation: cancellation)
    let requestId = request
    let pending = Task {
      try await run.1(context, .object([.init("itemId", .string("tunnel")), .init("requestId", .string(requestId))]))
    }
    await latch.waitUntilEntered()
    cancellation.cancel()
    await latch.resume()
    do {
      _ = try await pending.value
      Issue.record("A cancelled tool action should not succeed")
    } catch is CancellationError { }
    #expect(await execution.starts == 0)
    #expect(await lease.claims == 0)
  }

  @Test func sameItemReentrancyCannotOpenTwoApprovalRequests() async throws {
    let latch = DiscoveryBackgroundLatch()
    let lease = DiscoveryBackgroundLease()
    let execution = DiscoveryBackgroundExecution()
    let item = try definition()
    let projection = try paths()
    let owner = try BackendArrivalBackground(deviceId: "device", ports: .init(definitions: { [item] },
      paths: { projection }, authorize: { _ in await latch.authorize() }, secret: { _ in nil },
      lease: lease, execution: execution, changed: { _ in }))
    let requestId = request
    let first = Task { try await owner.runHere(itemId: "tunnel", requestId: requestId) }
    await latch.waitUntilEntered()
    #expect(try await owner.runHere(itemId: "tunnel", requestId: request) == .waiting(.alreadyRunning))
    await latch.resume()
    #expect(try await first.value == .running(runId: "run-1"))
    #expect(await execution.starts == 1)
  }

  @Test func registeredToolFailureDoesNotEchoUnderlyingSensitiveError() async throws {
    let projection = try paths()
    let background = try BackendArrivalBackground(deviceId: "device", ports: .init(definitions: {
      throw NativeRPCError(code: "fixture", message: "synthetic-sensitive-error")
    }, paths: { projection }, authorize: { _ in true }, secret: { _ in nil },
      lease: DiscoveryBackgroundLease(), execution: DiscoveryBackgroundExecution(), changed: { _ in }))
    let server = BackendNativeMCPServer()
    try await BackendArrivalBackgroundTools.register(on: server, ownerID: "fixture-arrival", discovery: discovery(), background: background)
    let registrations = await server.registrations()
    let read = try #require(registrations.first { $0.0.id == "cloud.arrival.background" })
    let context = BackendMCPCallContext(sessionID: "fixture-session", machineID: "fixture-machine", projectRoot: nil,
      attended: true, allowedTools: ["cloud.arrival.background"], allowedTiers: [.read], cancellation: .init())
    let answer = try await read.1(context, .object([]))
    #expect(answer.isError)
    #expect(!answer.content.map(\.compact).joined().contains("synthetic-sensitive-error"))
  }
}

private enum DiscoveryBackgroundFixtureFailure: Error { case unavailable }

private actor DiscoveryBackgroundPaths {
  private var paths: [String] = []
  func record(_ path: String) { paths.append(path) }
  func values() -> [String] { paths }
}

private actor DiscoveryBackgroundApproval {
  private let allowed: Bool
  private(set) var calls = 0
  init(allowed: Bool = true) { self.allowed = allowed }
  func authorize(_ definition: BackendArrivalBackgroundDefinition) -> Bool {
    calls += 1
    return allowed
  }
}

private actor DiscoveryBackgroundLatch {
  private var entered = false
  private var arrival: CheckedContinuation<Void, Never>?
  private var pending: CheckedContinuation<Bool, Never>?
  func authorize() async -> Bool {
    entered = true
    arrival?.resume()
    arrival = nil
    return await withCheckedContinuation { pending = $0 }
  }
  func waitUntilEntered() async {
    if entered { return }
    await withCheckedContinuation { arrival = $0 }
  }
  func resume() {
    pending?.resume(returning: true)
    pending = nil
  }
}

private actor DiscoveryBackgroundLease: BackendArrivalBackgroundLeasePort {
  private let current: Bool
  private let releaseFails: Bool
  private let foreign: Bool
  private var held: BackendArrivalBackgroundLease?
  private(set) var claims = 0
  private(set) var releases = 0
  init(current: Bool = true, releaseFails: Bool = false, foreign: Bool = false) {
    self.current = current
    self.releaseFails = releaseFails
    self.foreign = foreign
  }
  func claim(itemId: String, deviceId: String, requestId: String, definitionHash: String) -> BackendArrivalBackgroundClaim {
    claims += 1
    if let held {
      if held.deviceId == deviceId && held.requestId == requestId && held.definitionHash == definitionHash { return .acquired(held) }
      return .busy
    }
    let lease = BackendArrivalBackgroundLease(leaseId: "fixture-lease", itemId: itemId,
      deviceId: foreign ? "other-device" : deviceId, requestId: requestId, definitionHash: definitionHash)
    held = lease
    return .acquired(lease)
  }
  func isCurrent(_ lease: BackendArrivalBackgroundLease) -> Bool { current && held == lease }
  func release(_ lease: BackendArrivalBackgroundLease) throws {
    releases += 1
    if releaseFails { throw DiscoveryBackgroundFixtureFailure.unavailable }
    if held == lease { held = nil }
  }
}

private actor DiscoveryBackgroundExecution: BackendArrivalBackgroundExecutionPort {
  enum Mode: Sendable { case start, notStarted, uncertain }
  private let portsFree: Bool
  private let mode: Mode
  private var runs: [String: String] = [:]
  private(set) var starts = 0
  private(set) var probes = 0
  private(set) var last: BackendArrivalBackgroundInvocation?
  init(portsFree: Bool = true, mode: Mode = .start) {
    self.portsFree = portsFree
    self.mode = mode
  }
  func executableAvailable(_ executable: String, cwd: String) -> Bool {
    probes += 1
    return true
  }
  func portsAvailable(_ ports: [Int]) -> Bool { portsFree }
  func start(_ invocation: BackendArrivalBackgroundInvocation, lease: BackendArrivalBackgroundLease) throws -> BackendArrivalBackgroundStart {
    if let id = runs[lease.requestId] { return .started(runId: id) }
    last = invocation
    switch mode {
    case .notStarted: return .notStarted
    case .uncertain: throw DiscoveryBackgroundFixtureFailure.unavailable
    case .start:
      starts += 1
      let id = "run-" + String(starts)
      runs[lease.requestId] = id
      return .started(runId: id)
    }
  }
}

extension ArrivalDiscoveryBackgroundTests {
  @Test func joinedRestoredBackgroundStartsWithoutQuestionAndKeepsOtherComputerRunner() async throws {
    let lease = DiscoveryBackgroundLease()
    let execution = DiscoveryBackgroundExecution()
    let approval = DiscoveryBackgroundApproval(allowed: false)
    let first = try background(lease: lease, execution: execution, approval: approval)
    let second = try background(device: "other-device", lease: lease, execution: execution, approval: approval)
    #expect(try await first.restored(itemId: "tunnel", requestId: request) == .running(runId: "run-1"))
    #expect(try await second.restored(itemId: "tunnel", requestId: request) == .waiting(.alreadyRunning))
    #expect(await approval.calls == 0)
    #expect(await execution.starts == 1)
    #expect(try BackendArrivalBackgroundTools.definitions().allSatisfy { $0.id != "cloud.arrival.run_here" })
  }
}
