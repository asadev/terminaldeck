import Foundation
import CryptoKit
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// Joined dependency fixture only. Every provider/process/key/service port is synthetic.
@MainActor
final class ArrivalB10CompositionTests: XCTestCase {
  static let kinds: Set<String> = ["memory", "seats", "rules", "projects", "settings", "tasks",
    "project-folders", "cloud-folder", "artifacts", "code", "keys", "ai-settings", "ai-programs",
    "app-history", "chats", "app-chats", "browser", "browser-logins", "servers", "devices", "background"]

  struct NoHTTP: ArrivalHTTPPort, BackendCloudAccountHTTP {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      throw ArrivalFailure.unavailable
    }
    func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse {
      throw ArrivalFailure.unavailable
    }
  }

  @MainActor final class Fixture {
    let directory: URL
    let root: BackendCompositionRoot
    let state: BackendCompositionState
    let authority: BackendCompositionAuthority
    let production: NativeCompositionProduction
    let context: NativeArrivalWaveContext

    init(enabled: Bool = true, entitled: Bool = true, hasOwners: Bool = true, directory: URL? = nil) async throws {
      let directory = directory ?? FileManager.default.temporaryDirectory.appendingPathComponent("arrival-b10-" + UUID().uuidString)
      self.directory = directory
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      let home = directory.appendingPathComponent("home")
      try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
      let environment = ["HOME": home.path, "PATH": "/nonexistent-b10-bin"]
      let store = try NativeStateStore(file: directory.appendingPathComponent("state.json"), ownership: .readOnly)
      let root = try BackendCompositionRoot(dataRoot: directory, state: store, environment: environment, home: home.path)
      self.root = root
      let state = await BackendCompositionState.make(store: store, settings: root.settings, dataRoot: directory,
        registry: root.registry, copilotRoot: { _ in home.appendingPathComponent("hoot").path })
      self.state = state
      let account = try BackendAccountConfiguration(dataDirectory: directory, homeDirectory: home,
        appName: "B10 Fixture", appID: "b10fixture", helperExecutable: directory.appendingPathComponent("no-helper"),
        inheritedEnvironment: environment)
      let production = try NativeCompositionProduction(root: root, state: state,
        engineConfiguration: .init(source: .unavailable(.bundledEngine("synthetic fixture")), dataRoot: directory),
        window: { nil }, showProject: { _ in false }, whereWindow: { .null }, report: { _ in },
        arrivalConfiguration: account)
      self.production = production
      let authority = try BackendCompositionAuthority(prepared: root.preparedSessions, state: state,
        configuration: account, coreContexts: production.joins.contexts,
        gate: .init(authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in }), hidden: .init())
      self.authority = authority
      try production.joins.bind(authority: authority)
      let config = try CloudAccountConfiguration(baseURL: XCTUnwrap(URL(string: "https://b10.test/v1")),
        issuer: "https://b10.test/auth/v1", websiteStartURL: XCTUnwrap(URL(string: "https://b10.test/start")),
        storeAuthURL: XCTUnwrap(URL(string: "https://b10.test/auth/v1")), publishableKey: "synthetic-public",
        deviceLabel: "Fixture Mac", appVersion: "fixture", environment: .fixture)
      let identity = BackendCloudAccountIdentity(configuration: config,
        store: .init(read: { throw ArrivalFailure.unavailable }, write: { _ in throw ArrivalFailure.unavailable },
          remove: { throw ArrivalFailure.unavailable }), http: NoHTTP())
      let subject = CloudSubject(issuer: config.issuer, sub: "00000000-0000-4000-8000-000000000002")
      func publicKey() -> CloudPublicJWK {
        let bytes = P256.Signing.PrivateKey().publicKey.x963Representation
        return .init(kty: "EC", crv: "P-256", x: BackendCloudAccountIdentity.base64(Data(bytes[1..<33])),
          y: BackendCloudAccountIdentity.base64(Data(bytes[33..<65])))
      }
      let key = publicKey(), wrap = publicKey()
      let device = CloudDeviceRegistration(deviceId: "00000000-0000-4000-8000-000000000010", label: "Fixture Mac",
        platform: .macos, appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: wrap)
      let caps = try ArrivalCapabilities(requestId: UUID().uuidString.lowercased(), protocolName: "td-arrival-2",
        enabled: enabled, storageEntitled: entitled, formats: ["td-bundle-2", "td-index-2"], maxPartBytes: .init(1024),
        maxParts: 100, transfersPerDevice: 2, transfersPerAccount: 4, openUploadsPerDevice: 2,
        controlBodyBytes: 4096, storageLimitBytes: .init(10000), storedBytes: .zero, reservedBytes: .zero,
        unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
      let transport = try CloudArrivalTransport(endpoint: .init(base: config.baseURL, environment: .test,
        objectHosts: ["b10.test"]), subject: subject, auth: identity, http: NoHTTP())
      let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
        sessionId: "synthetic-session", capabilities: caps, transport: transport,
        brain: { _ in throw ArrivalFailure.unavailable }, local: BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId,
          read: { throw ArrivalFailure.unavailable }, write: { _ in throw ArrivalFailure.unavailable }),
        approved: { throw ArrivalFailure.unavailable })
      let records = BackendArrivalComposition.Records(resolve: { kind, epoch in
        let rows = ["memory": "I01", "seats": "I10", "settings": "I21", "tasks": "I12"]
        guard let row = rows[kind] else { throw ArrivalFailure.unavailable }
        let adapter = RecordProvider(row: row)
        return [try .init(kind: kind, adapter: adapter, keyEpoch: epoch,
          taskLinks: { _ in .init(comments: CloudValue(.array([])), attachments: [], runHistory: []) },
          taskPlacement: { _, _ in false })]
      }, current: { true }, keyEpoch: { 1 }, disposition: { _ in .required })
      let engine = try BackendArrivalComposition.Engine(subject: subject.sub, directory: directory.appendingPathComponent("arrival"),
        transport: transport, unlock: unlock, records: records)
      let owners = NativeArrivalWaveOwners(root: root, production: production, browser: { throw ArrivalFailure.unavailable })
      context = .init(shared: .init(subject: subject.sub, device: device, directory: directory.appendingPathComponent("arrival"),
        capabilities: caps, transport: transport, engine: engine, lifetime: .init(), current: { true }),
        identity: identity, configuration: config, dataRoot: directory, recordOwners: nil, secretOwners: nil,
        owners: hasOwners ? owners : nil)
    }

    func close() async throws {
      context.shared.lifetime.invalidate()
      if let slot = production.arrivalB10ProgressOwner {
        await slot.progress.stopAndDrain()
        await slot.binding.stopAndDrain()
        production.arrivalB10ProgressOwner = nil
      }
      await context.shared.engine.stop()
      authority.close()
      await state.stop()
      try await root.shutdown()
      await root.state.close()
      try FileManager.default.removeItem(at: directory)
    }
  }

  final class ProgressProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private var submissions = 0
    private var actions: [(ArrivalPageAction, NativeRPCContext)] = []
    let lifetime = CloudArrivalWriteLifetime()
    func counts() -> (Int, Int) { lock.withLock { (reads, submissions) } }
    func perform(_ action: ArrivalPageAction, _ rpc: NativeRPCContext) { lock.withLock { actions.append((action, rpc)) } }
    var received: [(ArrivalPageAction, NativeRPCContext)] { lock.withLock { actions } }
    func owner() -> BackendArrivalW7Progress {
      .init(subject: "00000000-0000-4000-8000-000000000002", deviceId: "00000000-0000-4000-8000-000000000010", lifetime: lifetime,
        ports: .init(check: { try self.lifetime.check() }, fetch: { _, _, _ in
          self.lock.withLock { self.reads += 1 }
          let zero = ArrivalCounter.zero
          let counts = ArrivalProgressCounts(items: zero, bytes: zero, arrivedItems: zero, arrivedBytes: zero,
            arrivingItems: zero, arrivingBytes: zero, waitingItems: zero, waitingBytes: zero,
            transferBytesDone: zero, transferBytesTotal: zero, etaSeconds: nil)
          return .init(snapshot: .init(requestId: UUID().uuidString.lowercased(), generation: zero, asOf: 10,
            catalogComplete: true, deviceId: "00000000-0000-4000-8000-000000000010", mode: "full", totals: counts, rows: [], devices: [], nextCursor: nil))
        }, presentation: { _ in .init() }, sign: { _ in throw ArrivalFailure.unavailable }, submit: { _ in
          self.lock.withLock { self.submissions += 1 }
          throw ArrivalFailure.unavailable
        }, save: { _ in XCTFail("Code facts must not create a signed transfer report") }, load: { nil }))
    }
  }

  struct RecordProvider: BackendArrivalRecordCapturing {
    let row: String
    var inventoryRows: [String] { [row] }
    var arrivalRecordCapture: BackendArrivalRecords.Capture {
      .init(inventory: { try await self.sourceInventory() }, pages: { await self.snapshotPages(cut: $0) })
    }
    func sourceInventory() async throws -> [CloudSourceInventory] {
      [.init(sourceId: "b10." + row, inventoryRow: row, domain: "fixture", items: 0, bytes: 0,
        complete: true, blockedReasons: [])]
    }
    func snapshot(cut: CloudSnapshotCut) async throws -> CloudDomainSnapshot {
      .init(cut: cut, operations: [], files: [], coverage: [.init(sourceId: "b10." + row, inventoryRow: row,
        complete: true, items: 0, bytes: 0, blockedReasons: [])])
    }
    func changes(after: String?) async -> AsyncThrowingStream<CloudOperation, Error> { AsyncThrowingStream { $0.finish() } }
    func validateIncoming(_ operations: [CloudOperation], files: [CloudLocalBlob]) async throws -> CloudPreparedImport {
      throw ArrivalFailure.unavailable
    }
    func applyPrepared(_ prepared: CloudPreparedImport, origin: CloudImportOrigin) async throws -> CloudImportReceipt {
      throw ArrivalFailure.unavailable
    }
    func verify(_ receipt: CloudImportReceipt) async throws -> CloudVerification { throw ArrivalFailure.unavailable }
  }

  struct Provider: ArrivalSourcePort {
    let complete: Bool
    func snapshot(projectId: String?, kind: String) throws -> ArrivalSourceSnapshot {
      .init(scanComplete: complete, entries: AsyncThrowingStream { $0.finish() })
    }
    func read(entry: ArrivalEntry, offset: ArrivalCounter, maximumBytes: Int) throws -> Data { throw ArrivalFailure.unavailable }
  }

  func fixture(enabled: Bool = true, entitled: Bool = true, hasOwners: Bool = true) async throws -> Fixture {
    let value = try await Fixture(enabled: enabled, entitled: entitled, hasOwners: hasOwners)
    addTeardownBlock { try await value.close() }
    return value
  }

  func testSixResolversInstallWithoutOpeningAnyOwner() {
    let old = (NativeArrivalW1ProjectsOwners.resolve, NativeArrivalW2CodeBindings.resolve,
      NativeArrivalW3KeysOwners.resolve, NativeArrivalW4AI.bindOwners,
      NativeArrivalW5BrowserFactory.bindOwners, NativeArrivalW6BackgroundBindings.owners)
    defer {
      NativeArrivalW1ProjectsOwners.resolve = old.0; NativeArrivalW2CodeBindings.resolve = old.1
      NativeArrivalW3KeysOwners.resolve = old.2; NativeArrivalW4AI.bindOwners = old.3
      NativeArrivalW5BrowserFactory.bindOwners = old.4; NativeArrivalW6BackgroundBindings.owners = old.5
    }
    NativeArrivalB10Bindings.install(.init(files: { _ in XCTFail("eager files"); throw ArrivalFailure.unavailable },
      code: { _ in XCTFail("eager code"); throw ArrivalFailure.unavailable },
      secrets: { _ in XCTFail("eager keys"); throw ArrivalFailure.unavailable },
      ai: { _, _ in XCTFail("eager installer"); throw ArrivalFailure.unavailable },
      browser: { _, _, _, _ in XCTFail("eager browser"); throw ArrivalFailure.unavailable },
      background: { _, _ in XCTFail("eager discovery"); throw ArrivalFailure.unavailable }))
    XCTAssertNotNil(NativeArrivalW1ProjectsOwners.resolve)
    XCTAssertNotNil(NativeArrivalW2CodeBindings.resolve)
    XCTAssertNotNil(NativeArrivalW3KeysOwners.resolve)
    XCTAssertNotNil(NativeArrivalW4AI.bindOwners)
    XCTAssertNotNil(NativeArrivalW5BrowserFactory.bindOwners)
    XCTAssertNotNil(NativeArrivalW6BackgroundBindings.owners)
  }

  func testProductionResolverInstallationDoesNotConstructProviders() {
    let old = (NativeArrivalW1ProjectsOwners.resolve, NativeArrivalW2CodeBindings.resolve,
      NativeArrivalW3KeysOwners.resolve, NativeArrivalW4AI.bindOwners,
      NativeArrivalW5BrowserFactory.bindOwners, NativeArrivalW6BackgroundBindings.owners)
    defer {
      NativeArrivalW1ProjectsOwners.resolve = old.0; NativeArrivalW2CodeBindings.resolve = old.1
      NativeArrivalW3KeysOwners.resolve = old.2; NativeArrivalW4AI.bindOwners = old.3
      NativeArrivalW5BrowserFactory.bindOwners = old.4; NativeArrivalW6BackgroundBindings.owners = old.5
    }
    NativeArrivalB10Bindings.install()
    XCTAssertNotNil(NativeArrivalW4AI.bindOwners)
    XCTAssertNotNil(NativeArrivalW5BrowserFactory.bindOwners)
  }

  func testActiveFilesResolverReceivesTheRetainedRootAndProduction() async throws {
    let f = try await fixture()
    let resolve: NativeArrivalW1ProjectsOwners.Resolve = { context in
      XCTAssertTrue(context.owners?.root === f.root)
      XCTAssertTrue(context.owners?.production === f.production)
      XCTAssertNil(f.production.arrivalB5InstallerOwner)
      throw ArrivalFailure.unavailable
    }
    do { _ = try await NativeArrivalW1ProjectsFactory.make(f.context, resolve: resolve); XCTFail("Unavailable cannot become empty coverage") }
    catch { XCTAssertTrue(error is ArrivalFailure) }
  }

  func testOffFreeAndNoOwnerAdmissionDoesNotConstructAIOrBrowser() async throws {
    // Four expanded admission cases: disabled, free, no owner, and combined inactive.
    // The legacy capability HTTP path is reserved engine evidence, not exercised here.
    for flags in [(false, true, true), (true, false, true), (true, true, false), (false, false, false)] {
      let ai = try await NativeArrivalW4AI.admitted(enabled: flags.0, entitled: flags.1, hasOwners: flags.2) {
        XCTFail("Inactive admission constructed a provider"); throw ArrivalFailure.unavailable
      }
      let browser = try await NativeArrivalW5BrowserFactory.makeIfActive(enabled: flags.0, entitled: flags.1,
        ownersAvailable: flags.2) { XCTFail("Inactive admission opened a browser"); throw ArrivalFailure.unavailable }
      XCTAssertNil(ai.source)
      XCTAssertNil(browser.source)
      await ai.stop(); await browser.stop()
    }
  }

  func testNoOwnerProgressAndToolsCreateNoArrivalDirectory() async throws {
    let f = try await fixture(hasOwners: false)
    let progress = try await TDArrivalW7ProgressFactory.make(f.context)
    let tools = try await TDArrivalW9ToolsFactory.make(f.context)
    try await progress.start(); try await tools.start()
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.context.shared.directory.path))
    XCTAssertNil(f.production.arrivalB10ProgressOwner)
    XCTAssertNil(f.production.arrivalB5InstallerOwner)
    await progress.stop(); await tools.stop()
  }

  func testAllTwentyOneKindsUseTheSameRoutesAndExplicitCoverage() async throws {
    let f = try await fixture()
    let routes = await f.context.shared.engine.routes
    XCTAssertEqual(Self.kinds.count, 21)
    XCTAssertEqual(Self.kinds, BackendArrivalCatalogRuntime.contentKinds)
    for kind in Self.kinds {
      try await routes.attach(.init(id: "fixture." + kind, sourceKinds: [kind], source: Provider(complete: true)))
    }
    for kind in Self.kinds {
      let cut = try await routes.snapshot(projectId: nil, kind: kind)
      XCTAssertTrue(cut.scanComplete)
      var count = 0
      for try await _ in cut.entries { count += 1 }
      XCTAssertEqual(count, 0)
    }
  }

  func testFailedCoverageIsNotExhaustiveEmptyCoverage() async throws {
    let f = try await fixture()
    let routes = await f.context.shared.engine.routes
    try await routes.attach(.init(id: "failed", sourceKinds: ["keys"], source: Provider(complete: false)))
    let cut = try await routes.snapshot(projectId: nil, kind: "keys")
    XCTAssertFalse(cut.scanComplete)
  }

  func testSingleProgressOwnerReceivesCodeFactsWithoutTransferSamples() async throws {
    let f = try await fixture(), probe = ProgressProbe()
    let progress = probe.owner(), store = NativeArrivalStore(), presentation = NativeArrivalWavePresentation()
    let binding = NativeArrivalW7ProgressBinding(progress: progress, check: { try probe.lifetime.check() },
      localContext: { try f.authority.localContext() }, perform: { _, _ in }, store: store, presentation: presentation)
    let slot = NativeArrivalB10ProgressOwner(subject: f.context.shared.subject, lifetime: f.context.shared.lifetime,
      progress: progress, binding: binding)
    f.production.arrivalB10ProgressOwner = slot
    let status = BackendArrivalCode.Status(key: .init(projectId: "project", rootId: "root", repoId: "repository"),
      phase: .waiting, direction: .download, reason: .authentication)
    await NativeArrivalB10Bindings.codeProgress(f.context, status: status)
    let facts = try await progress.codeStatuses()
    XCTAssertEqual(facts, [status])
    XCTAssertEqual(probe.counts().1, 0)
    XCTAssertTrue(f.production.arrivalB10ProgressOwner?.progress === progress)
    await progress.stop(); await binding.stop()
  }

  func testOldAccountCannotWriteFactsIntoNewProgressSlot() async throws {
    let f = try await fixture(), probe = ProgressProbe(), progress = probe.owner()
    let binding = NativeArrivalW7ProgressBinding(progress: progress, check: {}, localContext: { try f.authority.localContext() },
      perform: { _, _ in }, store: NativeArrivalStore(), presentation: NativeArrivalWavePresentation())
    let next = NativeArrivalB10ProgressOwner(subject: "new-account", lifetime: .init(), progress: progress, binding: binding)
    f.production.arrivalB10ProgressOwner = next
    await NativeArrivalB10Bindings.codeProgress(f.context, status: .init(key: .init(projectId: "p", rootId: "r", repoId: "g"),
      phase: .restored, direction: .download))
    let facts = try await progress.codeStatuses()
    XCTAssertTrue(facts.isEmpty)
    XCTAssertTrue(f.production.arrivalB10ProgressOwner === next)
    await progress.stop(); await binding.stop()
  }

  func testOldPresentationStopPreservesNewAccountPage() async throws {
    let f = try await fixture(), store = NativeArrivalStore(), presentation = NativeArrivalWavePresentation()
    let first = ProgressProbe(), second = ProgressProbe()
    let one = NativeArrivalW7ProgressBinding(progress: first.owner(), check: {}, localContext: { try f.authority.localContext() },
      perform: { _, _ in }, store: store, presentation: presentation)
    let two = NativeArrivalW7ProgressBinding(progress: second.owner(), check: {}, localContext: { try f.authority.localContext() },
      perform: { _, _ in }, store: store, presentation: presentation)
    try await one.start(); try await two.start()
    let page = store.page
    await one.stop()
    XCTAssertTrue(store.page === page)
    XCTAssertTrue(store.attached)
    await two.stop()
    XCTAssertFalse(store.attached)
  }

  func testExistingSignInHookUsesThePageActionAndOriginalLocalAuthority() async throws {
    let f = try await fixture(), probe = ProgressProbe(), store = NativeArrivalStore()
    let presentation = NativeArrivalWavePresentation()
    let prompt = NativeArrivalStore.SignIn(provider: "codex", name: "Codex")
    presentation.signIns = { [prompt] }
    let binding = NativeArrivalW7ProgressBinding(progress: probe.owner(), check: {},
      localContext: { try f.authority.localContext() }, perform: { probe.perform($0, $1) },
      store: store, presentation: presentation)
    try await binding.start()
    XCTAssertEqual(store.signIns, [prompt])
    await store.signIn(prompt)
    XCTAssertEqual(probe.received.first?.0, .providerSignIn(provider: "codex"))
    XCTAssertEqual(probe.received.first?.1.caller, .nativeApp)
    await binding.stop()
  }

  func testHelloAndReconnectConsumeExistingEventHookWithoutPolling() async throws {
    let f = try await fixture(), probe = ProgressProbe(), store = NativeArrivalStore()
    let binding = NativeArrivalW7ProgressBinding(progress: probe.owner(), check: {},
      localContext: { try f.authority.localContext() }, perform: { _, _ in }, store: store,
      presentation: NativeArrivalWavePresentation())
    try await binding.start()
    try await binding.event("hello"); try await binding.event("reconnect"); try await binding.event("irrelevant")
    XCTAssertEqual(probe.counts().0, 3)
    await binding.stop()
    // E8 must forward these events; this fixture does not execute the coordinator.
  }

  func testStoppedProgressCannotProvideCodeOrSignTransferEvidence() async throws {
    let probe = ProgressProbe(), owner = probe.owner()
    await owner.stop()
    do { _ = try await owner.codeStatuses(); XCTFail("Stopped owner answered") }
    catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertEqual(probe.counts().1, 0)
  }

  func testRequiredSetPolicyKeepsAbsentBytesSeparateFromPhysicalReceipts() throws {
    let four = try ArrivalCounter(4)
    let entries = ["present", "absent"].map { id in
      ArrivalEntry(kind: "memory", recordId: id, projectId: nil, rootId: nil,
        versionId: "00000000-0000-4000-8000-000000000011", parents: [],
        originDeviceId: "00000000-0000-4000-8000-000000000010", modifiedAt: 10,
        storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "td-arrival-owned-record-1",
        payload: CloudValue(.object([])), rawBytes: four,
        rawSha256: CloudSyncBytes.hash(Data("data".utf8)), slices: [])
    }
    let proof = try ArrivalWholeSetProof.records(entries)
    let inventory = ArrivalInventory(complete: true, items: try .init(proof.count), bytes: try .init(proof.bytes),
      root: proof.root, kinds: [.init(kind: "memory", items: try .init(proof.count), bytes: try .init(proof.bytes), root: proof.root)])
    let receipt = ArrivalPlacementReceipt(recordId: entries[0].recordId, versionId: entries[0].versionId,
      rawSha256: entries[0].rawSha256)
    let rows = try BackendArrivalW7Progress.rows(inventory: inventory, entries: entries, scanComplete: true,
      receipts: [receipt], absences: [(entries[1], .notOnThisDevice)])
    let row = try XCTUnwrap(rows.first)
    XCTAssertEqual(row.arrivedBytes.value, 4)
    XCTAssertEqual(row.localAbsence?.bytes.value, 4)
    XCTAssertNil(row.verifiedRoot)
    XCTAssertEqual(row.localAbsence?.verified, true)
  }

  func testMeasuredTransferBoundaryRefusesNonActiveOrUnsuccessfulSamples() async throws {
    let probe = ProgressProbe(), progress = probe.owner()
    // Three expanded rejection cases; these do not stand in for E8 transfer execution.
    for sample in [ArrivalProgressSample(at: 1, transferredBytes: .zero, activeMilliseconds: 10),
      .init(at: 1, transferredBytes: try .init(4), activeMilliseconds: 0),
      .init(at: -1, transferredBytes: try .init(4), activeMilliseconds: 10)] {
      do { try await progress.measuredReport(generation: .zero, rows: [], direction: "download", sample: sample)
        XCTFail("Invalid transfer evidence was accepted")
      } catch { XCTAssertEqual(error as? ArrivalFailure, .invalidWire) }
    }
    XCTAssertEqual(probe.counts().1, 0)
    await progress.stop()
  }

}
