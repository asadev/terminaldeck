import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

@MainActor final class ArrivalProgressModelTests: XCTestCase {
  private typealias P = CloudArrivalProgress
  private let device = "00000000-0000-4000-8000-000000000001"
  private let root = String(repeating: "a", count: 64)
  private func c(_ n: Int64) throws -> ArrivalCounter { try ArrivalCounter(n) }

  private func row(_ kind: String = "memory", project: String? = nil, bytes: Int64 = 100,
                   state: String = "arriving", done: Int64 = 20, eta: Int64? = 61,
                   reason: String = "queued") throws -> ArrivalProgressSnapshotRow {
    let here = state == "here"
    let waiting = state == "waiting"
    return try ArrivalProgressSnapshotRow(kind: kind, projectId: project, targetRoot: root, verifiedRoot: here ? root : nil,
      items: c(1), bytes: c(bytes), arrivedItems: c(here ? 1 : 0), arrivedBytes: c(here ? bytes : 0),
      arrivingItems: c(!here && !waiting ? 1 : 0), arrivingBytes: c(!here && !waiting ? bytes : 0),
      waitingItems: c(waiting ? 1 : 0), waitingBytes: c(waiting ? bytes : 0),
      transferBytesDone: c(here ? bytes : done), transferBytesTotal: c(bytes), state: state,
      reason: reason, neededBytes: nil, etaSeconds: eta, verifiedAt: here ? 1000 : nil)
  }

  private func counts(_ rows: [ArrivalProgressSnapshotRow], eta: Int64? = 61) throws -> ArrivalProgressCounts {
    func total(_ key: KeyPath<ArrivalProgressSnapshotRow, ArrivalCounter>) throws -> ArrivalCounter {
      try c(rows.reduce(Int64(0)) { $0 + $1[keyPath: key].value })
    }
    return try ArrivalProgressCounts(items: total(\.items), bytes: total(\.bytes), arrivedItems: total(\.arrivedItems),
      arrivedBytes: total(\.arrivedBytes), arrivingItems: total(\.arrivingItems), arrivingBytes: total(\.arrivingBytes),
      waitingItems: total(\.waitingItems), waitingBytes: total(\.waitingBytes), transferBytesDone: total(\.transferBytesDone),
      transferBytesTotal: total(\.transferBytesTotal), etaSeconds: eta)
  }

  private func page(_ rows: [ArrivalProgressSnapshotRow], all: [ArrivalProgressSnapshotRow]? = nil,
                    cursor: String? = nil, generation: Int64 = 1, mode: String = "full", complete: Bool = true,
                    verified: Bool = false, ready: Bool = false, eta: Int64? = 61) throws -> P.Page {
    let totals = try counts(all ?? rows, eta: eta)
    let deviceRow = try ArrivalProgressDevice(deviceId: device, mode: mode, generation: c(generation), verified: verified,
      remainingBytes: c(totals.bytes.value - totals.arrivedBytes.value), lastReportAt: 1000,
      presence: .init(observedAt: 1000, stale: false))
    return try P.Page(snapshot: ArrivalProgressSnapshot(requestId: "00000000-0000-4000-8000-000000000002",
      generation: c(generation), asOf: 2000, catalogComplete: complete, deviceId: device, mode: mode,
      totals: totals, rows: rows, devices: [deviceRow], nextCursor: cursor,
      presence: .init(observedAt: 1000, stale: false)), readyToOpen: ready, deviceReadiness: [device: ready])
  }

  func testAllPagesKeepExactServiceTotalsAndDisjointKindProjects() throws {
    let entries = try [row("project-folders", project: "p1"), row("code", project: "p1", bytes: 200),
                       row("keys", project: "p1", bytes: 300), row("app-chats", project: "p2", bytes: 400)]
    let first = try page(Array(entries.prefix(2)), all: entries, cursor: "page2")
    let second = try page(Array(entries.suffix(2)), all: entries)
    let model = try P.reduce([first, second])
    XCTAssertEqual(model.totals, first.snapshot.totals)
    XCTAssertEqual(model.totals, second.snapshot.totals)
    XCTAssertEqual(model.totals.bytes.value, 1000)
    XCTAssertEqual(model.kinds.map(\.title), ["Projects", "Code", "Keys", "Chats"])
    XCTAssertEqual(model.kinds.reduce(0) { $0 + $1.counts.bytes.value }, 1000)
    for kind in model.kinds {
      let projects = try model.projects(kind: kind.key)
      XCTAssertEqual(projects.reduce(0) { $0 + $1.counts.bytes.value }, kind.counts.bytes.value)
    }
  }

  func testMoreThanOneServicePageIsReadWithPinnedGeneration() async throws {
    let entries = try (0..<201).map { try row("memory", project: "p\($0)") }
    let first = try page(Array(entries.prefix(200)), all: entries, cursor: "next")
    let last = try page(Array(entries.suffix(1)), all: entries)
    let log = Calls()
    let expectedDevice = device
    let model = try await P.read(deviceId: device) { device, generation, cursor in
      XCTAssertEqual(device, expectedDevice)
      await log.read(cursor ?? "first")
      if cursor == nil { XCTAssertNil(generation)
        return first
      }
      XCTAssertEqual(generation?.value, 1)
      return last
    }
    XCTAssertEqual(model.totals.items.value, 201)
    let reads = await log.reads
    XCTAssertEqual(reads, ["first", "next"])
  }

  func testPartialTransferIsNotAnArrivedFile() throws {
    let model = try P.reduce([page([row(bytes: 100_000_000, done: 20_000_000)])])
    XCTAssertEqual(model.totals.arrivedItems.value, 0)
    XCTAssertEqual(model.totals.arrivedBytes.value, 0)
    XCTAssertEqual(model.totals.transferBytesDone.value, 20_000_000)
    XCTAssertEqual(model.percent, 0)
    XCTAssertEqual(model.state, .arriving)
  }

  func testFullyDownloadedUnverifiedFileStillArriving() throws {
    let model = try P.reduce([page([row(done: 100)])])
    XCTAssertEqual(model.totals.arrivingItems.value, 1)
    XCTAssertEqual(model.state, .arriving)
  }

  func testMissingPagesMixedGenerationsAndDuplicateLeavesAreRefused() throws {
    let leaf = try row()
    XCTAssertThrowsError(try P.reduce([page([leaf], cursor: "next")]))
    XCTAssertThrowsError(try P.reduce([page([leaf], cursor: "next"), page([], generation: 2)]))
    XCTAssertThrowsError(try P.reduce([page([leaf, leaf])]))
  }

  func testChangedServiceTotalsAcrossPagesAreRefused() throws {
    XCTAssertThrowsError(try P.reduce([page([row()], cursor: "next"), page([row("code", bytes: 200)])]))
  }

  func testUnknownAndOfflineETAAreNeverInvented() throws {
    for reason in ["checking", "offline"] {
      let model = try P.reduce([page([row(state: "waiting", done: 0, eta: nil, reason: reason)], eta: nil)])
      XCTAssertNil(model.totals.etaSeconds)
      XCTAssertNil(model.kinds.first?.counts.etaSeconds)
      XCTAssertNil(P.minutes(model.totals.etaSeconds))
      XCTAssertEqual(model.kinds.first?.reasons, [reason])
    }
    XCTAssertEqual(P.minutes(61), "2 min")
    XCTAssertEqual(P.minutes(Int64.max), "153722867280912931 min")
    XCTAssertEqual(try P.gigabytes(c(1_500_000_000)), "1.5 GB")
  }

  func testServiceETAIsSharedAndGroupedWithoutThroughputEstimates() throws {
    let rows = try [row("chats", eta: 60), row("app-chats", eta: 180)]
    let model = try P.reduce([page(rows, eta: 240)])
    XCTAssertEqual(model.totals.etaSeconds, 240)
    XCTAssertEqual(model.kinds.first?.counts.etaSeconds, 180)
  }

  func testFullAndOnDemandCompletionAreDifferent() throws {
    let cached = try row(state: "here", eta: 0, reason: "")
    let full = try P.reduce([page([cached], verified: true, eta: 0)])
    XCTAssertEqual(full.title, "Here")
    XCTAssertEqual(full.devices.first?.title, "Has everything")
    let available = try P.reduce([page([row(state: "waiting", done: 0, eta: nil)], mode: "onDemand", ready: true, eta: nil)])
    XCTAssertEqual(available.title, "Ready to open")
    XCTAssertEqual(available.totals.arrivedBytes.value, 0)
    XCTAssertEqual(available.totals.bytes.value, 100)
    XCTAssertEqual(available.devices.first?.title, "Ready to open")
    let locked = try P.reduce([page([cached], mode: "onDemand", ready: false, eta: 0)])
    XCTAssertEqual(locked.state, .waiting)
  }

  func testUnknownCatalogNeverMeansEmptyComplete() throws {
    let model = try P.reduce([page([], complete: false, verified: true, ready: true)])
    XCTAssertEqual(model.state, .checking)
    XCTAssertEqual(model.devices.first?.state, .checking)
  }

  func testFullNeedsCurrentDeviceServiceProof() throws {
    let model = try P.reduce([page([row(state: "here", eta: 0)], verified: false, eta: 0)])
    XCTAssertNotEqual(model.state, .here)
    let current = try page([row(state: "here", eta: 0)], verified: true, eta: 0)
    let staleDevice = try ArrivalProgressDevice(deviceId: device, mode: "full", generation: c(0), verified: true,
      remainingBytes: c(0), lastReportAt: 500)
    let s = current.snapshot
    let stale = P.Page(snapshot: ArrivalProgressSnapshot(requestId: s.requestId, generation: s.generation, asOf: s.asOf,
      catalogComplete: s.catalogComplete, deviceId: s.deviceId, mode: s.mode, totals: s.totals, rows: s.rows,
      devices: [staleDevice], nextCursor: nil))
    let model2 = try P.reduce([stale])
    XCTAssertNotEqual(model2.state, .here)
    XCTAssertEqual(model2.devices.first?.state, .checking)
  }

  func testAliasesFoldOnceAndUnknownKindsStayVisible() throws {
    let kinds = ["memory", "rules", "seats", "projects", "project-folders", "code", "keys", "ai-settings", "ai-programs",
                 "ai-signins", "chats", "app-chats", "settings", "tasks", "cloud-folder", "artifacts", "browser", "browser-logins",
                 "servers", "devices", "background", "future-kind"]
    let model = try P.reduce([page(kinds.map { try row($0) })], labels: .init(kinds: ["future-kind": "Future\n kind"]))
    XCTAssertEqual(model.kinds.count, 16)
    XCTAssertEqual(Array(model.kinds.prefix(15)).map(\.title), P.Kind.allCases.map(\.title))
    XCTAssertEqual(model.kinds.last?.title, "Future kind")
    XCTAssertEqual(model.kinds.reduce(0) { $0 + $1.counts.items.value }, Int64(kinds.count))
    XCTAssertEqual(model.kinds.first { $0.title == "AI programs" }?.counts.items.value, 3)
  }

  func testIntentionalAbsenceIsRetainedWithoutClaimingHereOrDroppingCloudBytes() throws {
    for reason in ["sync_off", "not_here", "only_here"] {
      let model = try P.reduce([page([row(state: "waiting", done: 0, eta: nil, reason: reason)], eta: nil)])
      XCTAssertEqual(model.state, .waiting)
      XCTAssertEqual(model.totals.bytes.value, 100)
      XCTAssertEqual(model.kinds.first?.reasons, [reason])
    }
  }

  func testDeviceSwitchExplainsIntentWithoutChangingAnyServiceCounter() throws {
    let p = try page([row(state: "waiting", done: 0, eta: nil)], eta: nil)
    let model = try P.reduce([p], choices: .init(enabledKinds: ["memory": false]))
    XCTAssertEqual(model.title, "Sync is off")
    XCTAssertEqual(model.kinds.first?.statusTitle, "Sync is off")
    XCTAssertEqual(model.kinds.first?.syncEnabled, false)
    XCTAssertEqual(model.totals, p.snapshot.totals)
    XCTAssertNotEqual(model.state, .here)
    let ordinary = try P.reduce([p])
    XCTAssertEqual(ordinary.kinds.first?.syncEnabled, true)
    XCTAssertEqual(ordinary.title, "Waiting")
  }

  func testAdditiveServiceReadinessDecodesWithoutGuessingFromCachedBytes() throws {
    let p = try page([row(state: "waiting", done: 0, eta: nil)], mode: "onDemand", ready: true, eta: nil)
    var raw = try NativeRPCValue.parseJSON(CloudSyncCanonical.encode(p.snapshot))
    raw = raw.setting("readyToOpen", .bool(true)).setting("devices", .array((raw["devices"].elements ?? []).map {
      $0.setting("readyToOpen", .bool(true))
    }))
    let decoded = try P.Page.decode(raw.encodedJSON())
    XCTAssertTrue(decoded.readyToOpen)
    XCTAssertEqual(decoded.deviceReadiness[device], true)
    XCTAssertEqual(try P.reduce([decoded]).state, .readyToOpen)
    XCTAssertThrowsError(try P.Page.decode(raw.setting("readyToOpen", .string("yes")).encodedJSON()))
    XCTAssertThrowsError(try P.Page.decode(Data("{\"devices\":[],\"devices\":[]}".utf8)))
  }

  func testLargeCountersRemainExactAndPercentDoesNotOverflow() throws {
    let value = Int64.max
    let model = try P.reduce([page([row(bytes: value, state: "here", eta: 0)], verified: true, eta: 0)])
    XCTAssertEqual(model.totals.bytes.value, value)
    XCTAssertEqual(model.percent, 100)
  }

  func testReportKeepsDirectionAndNeverManufacturesVerifiedRoot() throws {
    let download = try report(direction: "download", verified: false, done: 100)
    XCTAssertNil(download.rows.first?.verifiedRoot)
    let upload = try report(direction: "upload", verified: false, done: 20)
    XCTAssertEqual(upload.direction, "upload")
    XCTAssertEqual(upload.rows.first?.arrivedItems.value, 0)
    XCTAssertThrowsError(try report(direction: "download", verified: true, done: 20))
  }

  private func report(direction: String, verified: Bool, done: Int64) throws -> ArrivalProgressReport {
    let row = try ArrivalProgressRow(kind: "memory", projectId: nil, targetRoot: root, verifiedRoot: verified ? root : nil,
      arrivedItems: c(verified ? 1 : 0), arrivedBytes: c(verified ? 100 : 0), arrivingItems: c(verified ? 0 : 1),
      arrivingBytes: c(verified ? 0 : 100), waitingItems: c(0), waitingBytes: c(0), transferBytesDone: c(done), transferBytesTotal: c(100))
    return try P.report(requestId: device, generation: c(1), reportSeq: c(1), mode: "full", direction: direction, rows: [row],
      sample: ArrivalProgressSample(at: 1000, transferredBytes: c(done), activeMilliseconds: 1000),
      signature: CloudSecretsCrypto.encode(Data(repeating: 1, count: 64)))
  }

  func testInertObservablePortReadsNothingAndChangesNothing() async throws {
    let port = ArrivalPagePort()
    XCTAssertNil(port.model)
    do { try await port.refresh()
      XCTFail("An unbound page cannot report completion")
    } catch { XCTAssertTrue(port.unavailable) }
    do { try await port.perform(.open)
      XCTFail("An unbound action cannot succeed")
    } catch { XCTAssertNil(port.model) }
  }

  func testPortRefreshAndSignOutResetUseInjectedStateOnly() async throws {
    let model = try P.reduce([page([row()])])
    let calls = Calls()
    let port = ArrivalPagePort(read: { _ in model }, action: { await calls.action($0) })
    try await port.refresh()
    XCTAssertEqual(port.model, model)
    try await port.perform(.providerSignIn(provider: "Fixture AI"))
    let actions = await calls.actions
    XCTAssertEqual(actions, [.providerSignIn(provider: "Fixture AI")])
    port.reset()
    XCTAssertNil(port.model)
  }

  private actor Calls {
    var reads: [String] = []
    var actions: [ArrivalPageAction] = []
    var tiers: [BackendMCPTier] = []
    var scopes: [String] = []
    func read(_ value: String) { reads.append(value) }
    func action(_ value: ArrivalPageAction) { actions.append(value) }
    func authorize(_ value: BackendMCPTier, deny: Bool) throws {
      tiers.append(value)
      if deny { throw NativeRPCError(code: "not-granted", message: "Fixture denial") }
    }
    func scope(_ context: BackendMCPCallContext, deny: Bool) throws {
      scopes.append(context.sessionID)
      if deny { throw NativeRPCError(code: "not-granted", message: "Fixture scope denial") }
    }
  }

  private func rig(deny: Bool = false, denyScope: Bool = false, model suppliedModel: P.Model? = nil) throws -> ([BackendDeckToolsDefinition], Calls) {
    let calls = Calls()
    let model: P.Model
    if let suppliedModel { model = suppliedModel }
    else { model = try P.reduce([page([row("memory", project: "fixture-project")])], labels: .init(projects: ["fixture-project": "Fixture project"])) }
    let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .session, sessionID: "fixture") },
      knownFolder: { _, value in value }, session: { _, _ in .null }, runnableProject: { _, value in value },
      rpc: { _ in throw P.Failure.unavailable }, authorize: { _, _, _, tier, _, _ in try await calls.authorize(tier, deny: deny) },
      record: { _, _, _, _ in })
    let ports = BackendArrivalProgressTools.Ports(scope: { context, _ in
      try await calls.scope(context, deny: denyScope)
      return ArrivalPageQuery()
    }, read: { _, _ in await calls.read("model")
      return model
    }, action: { _, _, action in await calls.action(action) })
    return (try BackendArrivalProgressTools.definitions(access: access, ports: ports), calls)
  }

  private func call(_ definitions: [BackendDeckToolsDefinition], _ id: String, args: NativeRPCValue = .object([]),
                    tiers: Set<BackendMCPTier> = [.read, .act, .alter], allowed: Bool = true) async throws -> BackendMCPToolReply {
    let tool = try XCTUnwrap(definitions.first { $0.id == id })
    let context = BackendMCPCallContext(sessionID: "fixture", machineID: "", projectRoot: nil, attended: true,
      allowedTools: allowed ? BackendArrivalProgressTools.allIDs : [], allowedTiers: tiers, cancellation: .init())
    return try await tool.handler(context, args)
  }

  func testToolsCoverEveryPageActionAndUseExistingTiers() async throws {
    let (definitions, calls) = try rig()
    XCTAssertEqual(Set(definitions.map(\.id)), BackendArrivalProgressTools.allIDs.subtracting(["cloud.arrival.run_here"]))
    for tool in definitions { XCTAssertEqual(tool.tier, BackendArrivalProgressTools.readIDs.contains(tool.id) ? .read : .act) }
    for id in BackendArrivalProgressTools.readIDs {
      let args: NativeRPCValue = id == "cloud.arrival.projects" ? .object([.init("kind", .string("memory"))]) : .object([])
      _ = try await call(definitions, id, args: args)
    }
    _ = try await call(definitions, "cloud.arrival.retry")
    _ = try await call(definitions, "cloud.arrival.provider_sign_in", args: .object([.init("provider", .string("Fixture AI"))]))
    let tiers = await calls.tiers
    XCTAssertEqual(tiers.filter { $0 == .read }.count, 4)
    XCTAssertEqual(tiers.filter { $0 == .act }.count, 2)
    let actions = await calls.actions
    XCTAssertEqual(actions.count, 3)
    XCTAssertTrue(actions.contains(.open))
    XCTAssertTrue(actions.contains(.retry(kind: nil, projectId: nil)))
    XCTAssertFalse(definitions.contains { $0.id == "cloud.arrival.run_here" })
    XCTAssertTrue(actions.contains(.providerSignIn(provider: "Fixture AI")))
  }

  func testDeniedApprovalNeverRunsMutationEvenWhenAttended() async throws {
    let (definitions, calls) = try rig(deny: true)
    do { _ = try await call(definitions, "cloud.arrival.retry")
      XCTFail("Expected the existing approval gate to refuse")
    } catch { }
    let actions = await calls.actions
    XCTAssertTrue(actions.isEmpty)
  }

  func testScopeRefusalHappensBeforeCountsAreRead() async throws {
    let (definitions, calls) = try rig(denyScope: true)
    do { _ = try await call(definitions, "cloud.arrival.status")
      XCTFail("Expected scope refusal")
    } catch { }
    let reads = await calls.reads
    let tiers = await calls.tiers
    XCTAssertTrue(reads.isEmpty)
    XCTAssertTrue(tiers.isEmpty)
  }

  func testToolAndTierGrantsCannotBeBypassedByCallingHandlerDirectly() async throws {
    let (definitions, calls) = try rig()
    for allowed in [true, false] {
      do { _ = try await call(definitions, "cloud.arrival.retry", tiers: [.read], allowed: allowed)
        XCTFail("Expected grant refusal")
      } catch { }
    }
    let actions = await calls.actions
    XCTAssertTrue(actions.isEmpty)
  }

  func testToolStatusUsesSameServiceTotalsAndNeverReturnsContentOrRoots() async throws {
    let (definitions, _) = try rig()
    let reply = try await call(definitions, "cloud.arrival.status")
    XCTAssertEqual(reply.structuredContent?["totals"]["bytes"], .string("100"))
    XCTAssertEqual(reply.structuredContent?["totals"]["arrivedBytes"], .string("0"))
    XCTAssertFalse(reply.structuredContent?.compact.contains(root) == true)
    XCTAssertFalse(reply.structuredContent?.compact.contains(device) == true)
    XCTAssertFalse(reply.structuredContent?.compact.contains("password") == true)
  }
}

extension ArrivalProgressModelTests {
  func testJoinedIntentionalAbsenceCompletesRequiredSetWithoutClaimingBytesHere() throws {
    let absence = ArrivalLocalAbsence(items: try c(1), bytes: try c(100), reason: "not_on_this_device", verified: true)
    let leaf = ArrivalProgressSnapshotRow(kind: "memory", projectId: nil, targetRoot: root, verifiedRoot: nil,
      items: try c(2), bytes: try c(200), arrivedItems: try c(1), arrivedBytes: try c(100), arrivingItems: .zero,
      arrivingBytes: .zero, waitingItems: .zero, waitingBytes: .zero, transferBytesDone: .zero, transferBytesTotal: .zero,
      state: "waiting", reason: "not_on_this_device", neededBytes: nil, etaSeconds: 0, verifiedAt: nil, localAbsence: absence)
    let totals = ArrivalProgressCounts(items: try c(2), bytes: try c(200), arrivedItems: try c(1), arrivedBytes: try c(100),
      arrivingItems: .zero, arrivingBytes: .zero, waitingItems: .zero, waitingBytes: .zero, transferBytesDone: .zero,
      transferBytesTotal: .zero, etaSeconds: 0, notHereItems: try c(1), notHereBytes: try c(100))
    let service = ArrivalProgressDevice(deviceId: device, mode: "full", generation: try c(1), verified: false,
      remainingBytes: .zero, lastReportAt: 1000, requiredSetComplete: true, presence: .init(observedAt: 1000, stale: false))
    let snapshot = ArrivalProgressSnapshot(requestId: "00000000-0000-4000-8000-000000000002", generation: try c(1),
      asOf: 2000, catalogComplete: true, deviceId: device, mode: "full", totals: totals, rows: [leaf], devices: [service], nextCursor: nil,
      requiredSetComplete: true, presence: .init(observedAt: 1000, stale: false))
    let decoded = try P.Page.decode(CloudArrivalWire.encode(snapshot))
    let model = try P.reduce([decoded])
    XCTAssertEqual(model.state, .requiredSetComplete)
    XCTAssertEqual(model.title, "Up to date")
    XCTAssertEqual(model.totals.arrivedBytes.value, 100)
    XCTAssertEqual(model.totals.notHereBytes.value, 100)
    XCTAssertEqual(model.kinds.first?.reasonTitle, "Not on this computer")
    XCTAssertEqual(model.devices.first?.title, "Up to date")
  }

  func testJoinedAbsenceReportCannotClaimDiskRootOrViewerUploadExclusion() throws {
    let absence = ArrivalLocalAbsence(items: try c(1), bytes: try c(100), reason: "sync_off", verified: true)
    let row = ArrivalProgressRow(kind: "memory", projectId: nil, targetRoot: root, verifiedRoot: root,
      arrivedItems: .zero, arrivedBytes: .zero, arrivingItems: .zero, arrivingBytes: .zero,
      waitingItems: .zero, waitingBytes: .zero, transferBytesDone: .zero, transferBytesTotal: .zero, localAbsence: absence)
    for (mode, direction) in [("full", "download"), ("full", "upload"), ("onDemand", "download")] {
      XCTAssertThrowsError(try P.report(requestId: device, generation: c(1), reportSeq: c(1), mode: mode, direction: direction,
        rows: [row], sample: .init(at: 1000, transferredBytes: .zero, activeMilliseconds: 0),
        signature: CloudSecretsCrypto.encode(Data(repeating: 0, count: 64))))
    }
  }

  func testJoinedStalePresenceKeepsArrivedBytesAndRefusesCurrentCompletion() throws {
    let leaf = try row(state: "here", done: 100, eta: nil, reason: "offline")
    let old = try page([leaf], verified: false, eta: nil).snapshot
    let deviceRow = ArrivalProgressDevice(deviceId: device, mode: "full", generation: old.generation, verified: false,
      remainingBytes: .zero, lastReportAt: 1000, requiredSetComplete: false, presence: .init(observedAt: 1000, stale: true))
    let snapshot = ArrivalProgressSnapshot(requestId: old.requestId, generation: old.generation, asOf: old.asOf,
      catalogComplete: true, deviceId: device, mode: "full", totals: old.totals, rows: [leaf], devices: [deviceRow], nextCursor: nil,
      requiredSetComplete: false, presence: .init(observedAt: 1000, stale: true))
    let model = try P.reduce([P.Page.decode(CloudArrivalWire.encode(snapshot))])
    XCTAssertEqual(model.totals.arrivedBytes.value, 100)
    XCTAssertEqual(model.state, .waiting)
    XCTAssertNil(model.totals.etaSeconds)
  }
}

extension ArrivalProgressModelTests {
  func testJoinedTypedTransportSnapshotKeepsViewerReadinessWithoutRawDecode() throws {
    let empty = try counts([], eta: 0)
    let viewer = ArrivalProgressDevice(deviceId: device, mode: "onDemand", generation: try c(1), verified: false,
      remainingBytes: .zero, lastReportAt: 1000, presence: .init(observedAt: 1000, stale: false), readyToOpen: true)
    let snapshot = ArrivalProgressSnapshot(requestId: "00000000-0000-4000-8000-000000000002", generation: try c(1),
      asOf: 2000, catalogComplete: true, deviceId: device, mode: "onDemand", totals: empty,
      rows: [], devices: [viewer], nextCursor: nil, presence: .init(observedAt: 1000, stale: false), readyToOpen: true)
    let model = try P.reduce([P.Page(snapshot: snapshot)])
    XCTAssertEqual(model.state, .readyToOpen)
    XCTAssertEqual(model.devices.first?.state, .readyToOpen)
  }
}

extension ArrivalProgressModelTests {
  func testJoinedViewerReadinessReportIsKeptInCanonicalWire() throws {
    let readiness = ArrivalViewerReadiness(catalogRoot: root, keysReady: true, selectedReady: true)
    let report = try P.report(requestId: device, generation: c(1), reportSeq: c(1), mode: "onDemand", direction: "download", rows: [],
      sample: .init(at: 1000, transferredBytes: .zero, activeMilliseconds: 0),
      signature: CloudSecretsCrypto.encode(Data(repeating: 1, count: 64)), readiness: readiness)
    let encoded = try CloudArrivalWire.encode(report)
    XCTAssertEqual(try CloudArrivalWire.decode(ArrivalProgressReport.self, from: encoded).readiness, readiness)
    XCTAssertThrowsError(try P.report(requestId: device, generation: c(1), reportSeq: c(1), mode: "full", direction: "download", rows: [],
      sample: report.sample, signature: report.signature, readiness: readiness))
  }

  func testJoinedToolsExposeIntentionalAbsenceAndServicePresence() async throws {
    let absence = ArrivalLocalAbsence(items: try c(1), bytes: try c(100), reason: "sync_off", verified: true)
    let leaf = ArrivalProgressSnapshotRow(kind: "memory", projectId: nil, targetRoot: root, verifiedRoot: nil,
      items: try c(1), bytes: try c(100), arrivedItems: .zero, arrivedBytes: .zero, arrivingItems: .zero, arrivingBytes: .zero,
      waitingItems: .zero, waitingBytes: .zero, transferBytesDone: .zero, transferBytesTotal: .zero, state: "waiting", reason: "sync_off",
      neededBytes: nil, etaSeconds: 0, verifiedAt: nil, localAbsence: absence)
    let totals = ArrivalProgressCounts(items: try c(1), bytes: try c(100), arrivedItems: .zero, arrivedBytes: .zero,
      arrivingItems: .zero, arrivingBytes: .zero, waitingItems: .zero, waitingBytes: .zero, transferBytesDone: .zero,
      transferBytesTotal: .zero, etaSeconds: 0, notHereItems: try c(1), notHereBytes: try c(100))
    let computer = ArrivalProgressDevice(deviceId: device, mode: "full", generation: try c(1), verified: false,
      remainingBytes: .zero, lastReportAt: 900, requiredSetComplete: true, presence: .init(observedAt: 1000, stale: false))
    let snapshot = ArrivalProgressSnapshot(requestId: device, generation: try c(1), asOf: 2000, catalogComplete: true,
      deviceId: device, mode: "full", totals: totals, rows: [leaf], devices: [computer], nextCursor: nil,
      requiredSetComplete: true, presence: .init(observedAt: 1000, stale: false))
    let model = try P.reduce([P.Page(snapshot: snapshot)])
    let (definitions, calls) = try rig(model: model)
    let status = try await call(definitions, "cloud.arrival.status")
    let kind = try XCTUnwrap(status.structuredContent?["kinds"].elements?.first)
    XCTAssertEqual(kind["notHereItems"], .string("1"))
    XCTAssertEqual(kind["notHereBytes"], .string("100"))
    XCTAssertEqual(kind["arrivedBytes"], .string("0"))
    let devices = try await call(definitions, "cloud.arrival.devices")
    let target = try XCTUnwrap(devices.structuredContent?["devices"].elements?.first)
    XCTAssertEqual(target["observedAt"], .string("1000"))
    XCTAssertEqual(target["stale"], .bool(false))
    XCTAssertEqual(target["requiredSetComplete"], .bool(true))
    let tiers = await calls.tiers
    XCTAssertEqual(tiers, [.read, .read])
  }
}
