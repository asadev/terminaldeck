import CryptoKit
import Foundation
import SwiftUI
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// WRITE-ONLY W7: synthetic service answers, ephemeral signing and in-memory journal.
/// 34 declared methods / 34 expanded XCTest cases; no parameterized cases.
@MainActor final class ArrivalW7ProgressTests: XCTestCase {
  nonisolated private static let device = "00000000-0000-4000-8000-000000000001"
  nonisolated private static let subject = "00000000-0000-4000-8000-000000000002"
  nonisolated private static let root = String(repeating: "a", count: 64)
  private enum Failure: Error { case read, submit, denied }

  private final class Fixture: @unchecked Sendable {
    let lock = NSLock()
    let lifetime = CloudArrivalWriteLifetime()
    let key = P256.Signing.PrivateKey()
    var pages: [CloudArrivalProgress.Page] = []
    var queries: [(String, ArrivalCounter?, String?)] = []
    var reports: [ArrivalProgressReport] = []
    var bytes: Data?
    var saves = 0
    var failRead = false
    var failSubmit = false
    var revokeAfterSign = false
    var actions: [ArrivalPageAction] = []
    var rpcOwners: [String] = []
    var scopes = 0
    var fetchGate: Gate?
    var answerHighWater: ArrivalCounter?

    func owner() -> BackendArrivalW7Progress {
      BackendArrivalW7Progress(subject: ArrivalW7ProgressTests.subject, deviceId: ArrivalW7ProgressTests.device,
        lifetime: lifetime, ports: .init(check: { try self.lifetime.check() }, fetch: { device, generation, cursor in
          if let gate = self.lock.withLock({ self.fetchGate }) { await gate.hold() }
          return try self.lock.withLock {
            self.queries.append((device, generation, cursor))
            if self.failRead { throw Failure.read }
            let index = cursor == nil ? 0 : 1
            guard self.pages.indices.contains(index) else { throw Failure.read }
            return self.pages[index]
          }
        }, presentation: { _ in
          .init(labels: .init(projects: ["deck": "Deck Project"], devices: [ArrivalW7ProgressTests.device: "Studio Mac"]))
        }, sign: { data in
          let signature = try self.key.signature(for: data).rawRepresentation
          if self.lock.withLock({ self.revokeAfterSign }) { self.lifetime.invalidate() }
          return BackendCloudAccountIdentity.base64(signature)
        }, submit: { report in
          try self.lock.withLock {
            self.reports.append(report)
            if self.failSubmit { throw Failure.submit }
            let sequence = self.answerHighWater ?? report.reportSeq
            self.answerHighWater = nil
            return .init(requestId: report.requestId, accepted: true, reportSeq: sequence, asOf: 5000)
          }
        }, save: { data in self.lock.withLock { self.bytes = data; self.saves += 1 } },
        load: { self.lock.withLock { self.bytes } }, now: { 5000 }))
    }

    func record(_ action: ArrivalPageAction, _ rpc: NativeRPCContext) {
      lock.withLock { actions.append(action); rpcOwners.append(rpc.ownerID) }
    }
  }

  private func c(_ value: Int64) throws -> ArrivalCounter { try ArrivalCounter(value) }

  private func page(stale: Bool = false, absent: Bool = false, complete: Bool = true,
    cursor: String? = nil, includeRow: Bool = true, generation: Int64 = 7) throws -> CloudArrivalProgress.Page {
    let absence = absent ? try ArrivalLocalAbsence(items: c(1), bytes: c(10), reason: "not_on_this_device", verified: true) : nil
    let counts = try ArrivalProgressCounts(items: c(2), bytes: c(20), arrivedItems: c(absent ? 1 : 2),
      arrivedBytes: c(absent ? 10 : 20), arrivingItems: .zero, arrivingBytes: .zero, waitingItems: .zero,
      waitingBytes: .zero, transferBytesDone: .zero, transferBytesTotal: .zero, etaSeconds: stale ? nil : 0,
      notHereItems: c(absent ? 1 : 0), notHereBytes: c(absent ? 10 : 0))
    let row = try ArrivalProgressSnapshotRow(kind: "code", projectId: "deck", targetRoot: Self.root,
      verifiedRoot: absent ? nil : Self.root, items: c(2), bytes: c(20), arrivedItems: counts.arrivedItems,
      arrivedBytes: counts.arrivedBytes, arrivingItems: .zero, arrivingBytes: .zero, waitingItems: .zero,
      waitingBytes: .zero, transferBytesDone: .zero, transferBytesTotal: .zero,
      state: absent ? "waiting" : "here", reason: absent ? "not_on_this_device" : "", neededBytes: nil,
      etaSeconds: stale ? nil : 0, verifiedAt: absent ? nil : 1000, localAbsence: absence)
    let presence = ArrivalPresence(observedAt: 1000, stale: stale)
    let device = try ArrivalProgressDevice(deviceId: Self.device, mode: "full", generation: c(generation),
      verified: !absent && !stale, remainingBytes: .zero, lastReportAt: 1000,
      requiredSetComplete: !stale, presence: presence)
    return try .init(snapshot: .init(requestId: UUID().uuidString.lowercased(), generation: c(generation), asOf: 5000,
      catalogComplete: complete, deviceId: Self.device, mode: "full", totals: counts,
      rows: includeRow ? [row] : [], devices: [device], nextCursor: cursor,
      requiredSetComplete: absent && !stale, presence: presence))
  }

  private func binding(_ fixture: Fixture, owner: BackendArrivalW7Progress,
    store: NativeArrivalStore, presentation: NativeArrivalWavePresentation) -> NativeArrivalW7ProgressBinding {
    NativeArrivalW7ProgressBinding(progress: owner, check: { try fixture.lifetime.check() },
      localContext: { NativeRPCContext(caller: .nativeApp, ownerID: "synthetic-ui") },
      perform: { action, rpc in fixture.record(action, rpc) }, store: store, presentation: presentation)
  }

  private func entry(_ id: String = "record") throws -> ArrivalEntry {
    .init(kind: "memory", recordId: id, projectId: nil, rootId: nil, versionId: "00000000-0000-4000-8000-000000000003", parents: [],
      originDeviceId: Self.device, modifiedAt: 1000, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
      payloadType: "td-arrival-owned-record-1", payload: CloudValue(.object([])), rawBytes: .zero,
      rawSha256: CloudSecretsCrypto.hash(Data()), slices: [])
  }

  private func inventory(_ entries: [ArrivalEntry], complete: Bool = true) throws -> ArrivalInventory {
    let proof = try ArrivalWholeSetProof.records(entries)
    return try .init(complete: complete, items: c(proof.count), bytes: c(proof.bytes), root: proof.root,
      kinds: [.init(kind: "memory", items: c(proof.count), bytes: c(proof.bytes), root: proof.root)])
  }

  private func reportRow(_ kind: String = "memory") -> ArrivalProgressRow {
    .init(kind: kind, projectId: nil, targetRoot: Self.root, verifiedRoot: Self.root,
      arrivedItems: .zero, arrivedBytes: .zero, arrivingItems: .zero, arrivingBytes: .zero,
      waitingItems: .zero, waitingBytes: .zero, transferBytesDone: .zero, transferBytesTotal: .zero)
  }

  func testRuntimeFactoryIsDiscoverableOnlyThroughItsFrozenName() {
    let factories = NativeArrivalWave.factories { $0 == "TDArrivalW7ProgressFactory" ? NSClassFromString($0) : nil }
    XCTAssertEqual(factories.count, 1)
    XCTAssertTrue(factories.first is TDArrivalW7ProgressFactory.Type)
    XCTAssertTrue(NativeArrivalWave.factories(discover: { _ in nil }).isEmpty)
  }

  func testConstructionStartsNoServiceOrOwnerEffects() async {
    let fixture = Fixture()
    let owner = fixture.owner()
    let store = NativeArrivalStore()
    _ = binding(fixture, owner: owner, store: store, presentation: NativeArrivalWavePresentation())
    XCTAssertFalse(store.attached)
    XCTAssertTrue(fixture.queries.isEmpty)
    XCTAssertEqual(fixture.saves, 0)
    XCTAssertTrue(fixture.reports.isEmpty)
    await owner.stop()
  }

  func testActiveBindingReadsActualPageAndProjectsWithNames() async throws {
    let fixture = Fixture()
    fixture.pages = [try page()]
    let store = NativeArrivalStore(), presentation = NativeArrivalWavePresentation()
    let binding = binding(fixture, owner: fixture.owner(), store: store, presentation: presentation)
    try await binding.start()
    XCTAssertTrue(store.attached)
    store.select(kind: "code")
    XCTAssertEqual(try store.projects().first?.title, "Deck Project")
    XCTAssertEqual(store.model?.totals.arrivedBytes.value, 20)
    XCTAssertEqual(presentation.profileProgress(Self.device), "Has everything")
    XCTAssertEqual(fixture.queries.count, 1)
    binding.stop()
  }

  func testPresenceIsServiceOwnedAndKeepsStaleBytes() async throws {
    let fixture = Fixture()
    fixture.pages = [try page(stale: true)]
    let model = try await fixture.owner().read()
    XCTAssertEqual(model.totals.arrivedBytes.value, 20)
    XCTAssertEqual(model.devices.first?.service.presence?.observedAt, 1000)
    XCTAssertEqual(model.devices.first?.state, .checking)
    XCTAssertNil(model.totals.etaSeconds)
    XCTAssertEqual(model.state, .waiting)
  }

  func testRequiredSetCompletionDoesNotCountAbsentBytesAsHere() async throws {
    let fixture = Fixture()
    fixture.pages = [try page(absent: true)]
    let model = try await fixture.owner().read()
    XCTAssertEqual(model.state, .requiredSetComplete)
    XCTAssertEqual(model.totals.arrivedBytes.value, 10)
    XCTAssertEqual(model.totals.notHereBytes.value, 10)
    XCTAssertTrue(NativeArrivalWords.summary(model).contains("not on this Mac"))
  }

  func testAllPagesAreFetchedWithPinnedGeneration() async throws {
    let fixture = Fixture()
    fixture.pages = [try page(cursor: "next", includeRow: false), try page()]
    let model = try await fixture.owner().read()
    XCTAssertEqual(model.totals.items.value, 2)
    XCTAssertEqual(fixture.queries.count, 2)
    XCTAssertEqual(fixture.queries[1].1?.value, 7)
    XCTAssertEqual(fixture.queries[1].2, "next")
  }

  func testMixedGenerationPagesRefuseAWholeAccountAnswer() async throws {
    let fixture = Fixture()
    fixture.pages = [try page(cursor: "next", includeRow: false), try page(generation: 8)]
    do { _ = try await fixture.owner().read(); XCTFail("Mixed pages must fail") }
    catch { XCTAssertEqual(error as? CloudArrivalProgress.Failure, .snapshotChanged) }
  }

  func testMissingPageIsUnavailableNotAnEmptyCloud() async throws {
    let fixture = Fixture()
    fixture.pages = [try page(cursor: "next", includeRow: false)]
    let store = NativeArrivalStore(), presentation = NativeArrivalWavePresentation()
    let binding = binding(fixture, owner: fixture.owner(), store: store, presentation: presentation)
    try await binding.start()
    XCTAssertNil(store.model)
    XCTAssertNotNil(store.problem)
    binding.stop()
  }

  func testRemainingSignInUsesSameActionOwnerAndLocalContext() async throws {
    let fixture = Fixture()
    fixture.pages = [try page()]
    let store = NativeArrivalStore(), presentation = NativeArrivalWavePresentation()
    let signIn = NativeArrivalStore.SignIn(provider: "synthetic", name: "Synthetic Program")
    presentation.signIns = { [signIn, signIn] }
    let binding = binding(fixture, owner: fixture.owner(), store: store, presentation: presentation)
    try await binding.start()
    XCTAssertEqual(store.signIns, [signIn])
    await store.signIn(signIn)
    XCTAssertEqual(fixture.actions, [.providerSignIn(provider: "synthetic")])
    XCTAssertEqual(fixture.rpcOwners, ["synthetic-ui"])
    binding.stop()
  }

  func testNoProviderPromptIsInventedFromAnInstalledRow() async throws {
    let fixture = Fixture()
    fixture.pages = [try page()]
    let store = NativeArrivalStore(), presentation = NativeArrivalWavePresentation()
    let binding = binding(fixture, owner: fixture.owner(), store: store, presentation: presentation)
    try await binding.start()
    XCTAssertTrue(store.signIns.isEmpty)
    XCTAssertTrue(fixture.actions.isEmpty)
    binding.stop()
  }

  func testEventsRefreshWithoutPollingOrUnrelatedEvents() async throws {
    let fixture = Fixture()
    fixture.pages = [try page()]
    let store = NativeArrivalStore(), presentation = NativeArrivalWavePresentation()
    let binding = binding(fixture, owner: fixture.owner(), store: store, presentation: presentation)
    try await binding.start()
    try await binding.event("unrelated")
    XCTAssertEqual(fixture.queries.count, 1)
    try await binding.event("arrival.changed")
    try await binding.event("reconnect")
    try await binding.event("page-open")
    XCTAssertEqual(fixture.queries.count, 4)
    binding.stop()
  }

  func testStopDetachesProfileAndPageWithoutClearingOtherOwners() async throws {
    let fixture = Fixture()
    fixture.pages = [try page()]
    let owner = fixture.owner(), store = NativeArrivalStore(), presentation = NativeArrivalWavePresentation()
    presentation.signIns = { [.init(provider: "synthetic", name: "Synthetic")] }
    let binding = binding(fixture, owner: owner, store: store, presentation: presentation)
    try await binding.start()
    await owner.stop()
    binding.stop()
    binding.stop()
    XCTAssertFalse(store.attached)
    XCTAssertNil(store.model)
    XCTAssertNil(presentation.profileProgress(Self.device))
    XCTAssertEqual(presentation.signIns().count, 1, "W4 owns sign-in presentation")
  }

  func testOldAccountStopCannotDetachNewAccountProjection() async throws {
    let fixture = Fixture()
    fixture.pages = [try page()]
    let store = NativeArrivalStore(), presentation = NativeArrivalWavePresentation()
    let old = binding(fixture, owner: fixture.owner(), store: store, presentation: presentation)
    let new = binding(fixture, owner: fixture.owner(), store: store, presentation: presentation)
    try await old.start()
    try await new.start()
    old.stop()
    XCTAssertTrue(store.attached)
    XCTAssertEqual(presentation.profileProgress(Self.device), "Has everything")
    new.stop()
  }

  func testReportIsSignedPersistedAndMonotonicallySequenced() async throws {
    let fixture = Fixture(), owner: BackendArrivalW7Progress
    owner = fixture.owner()
    try await owner.report(generation: c(7), rows: [reportRow()])
    try await owner.report(generation: c(7), rows: [reportRow()])
    XCTAssertEqual(fixture.reports.map { $0.reportSeq.value }, [1, 2])
    XCTAssertEqual(fixture.saves, 4)
    let report = try XCTUnwrap(fixture.reports.first)
    let signature = try P256.Signing.ECDSASignature(rawRepresentation: CloudSecretsCrypto.decode(report.signature, count: 64))
    XCTAssertTrue(fixture.key.publicKey.isValidSignature(signature,
      for: try BackendArrivalW7Progress.signingBytes(subject: Self.subject, report: report)))
    XCTAssertEqual(report.sample.activeMilliseconds, 0)
    XCTAssertEqual(report.sample.transferredBytes, .zero)
  }

  func testFailedDeliveryReplaysTheDurableSignedReportAfterRecreation() async throws {
    let fixture = Fixture()
    fixture.failSubmit = true
    let first = fixture.owner()
    do { try await first.report(generation: c(7), rows: [reportRow()]); XCTFail("Expected failure") } catch {}
    let saved = try XCTUnwrap(fixture.reports.first)
    fixture.failSubmit = false
    await first.stop()
    try await fixture.owner().report(generation: c(7), rows: [reportRow()])
    XCTAssertEqual(fixture.reports[1], saved)
    XCTAssertEqual(fixture.reports.last?.reportSeq.value, 2)
  }

  func testActualJournalWriterRejectsAccountSwitchAfterSigning() async throws {
    let fixture = Fixture()
    fixture.revokeAfterSign = true
    do { try await fixture.owner().report(generation: c(7), rows: [reportRow()]); XCTFail("Expected cancellation") }
    catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertEqual(fixture.saves, 0)
    XCTAssertTrue(fixture.reports.isEmpty)
  }

  func testStoppedOwnerCannotReadReportOrWrite() async throws {
    let fixture = Fixture(), owner: BackendArrivalW7Progress
    owner = fixture.owner()
    await owner.stop()
    do { _ = try await owner.read(); XCTFail("Stopped read") } catch { XCTAssertTrue(error is CancellationError) }
    do { try await owner.report(generation: c(7), rows: [reportRow()]); XCTFail("Stopped write") }
    catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertTrue(fixture.queries.isEmpty)
    XCTAssertEqual(fixture.saves, 0)
  }

  func testFailedAndIncompleteScanCannotBecomePhysicalCompletion() throws {
    let entry = try entry()
    XCTAssertThrowsError(try BackendArrivalW7Progress.rows(inventory: inventory([entry]), entries: [entry],
      scanComplete: false, receipts: [], absences: []))
    XCTAssertThrowsError(try BackendArrivalW7Progress.rows(inventory: inventory([entry], complete: false), entries: [entry],
      scanComplete: true, receipts: [], absences: []))
    let rows = try BackendArrivalW7Progress.rows(inventory: inventory([entry]), entries: [entry],
      scanComplete: true, receipts: [], absences: [])
    XCTAssertEqual(rows.first?.waitingItems.value, 1)
    XCTAssertNil(rows.first?.verifiedRoot)
  }

  func testReceiptAndIntentionalAbsenceStaySeparateInSignedRows() throws {
    let here = try entry("here"), absent = try entry("absent")
    let rows = try BackendArrivalW7Progress.rows(inventory: inventory([here, absent]), entries: [here, absent],
      scanComplete: true, receipts: [.init(recordId: here.recordId, versionId: here.versionId, rawSha256: here.rawSha256)],
      absences: [(absent, .notOnThisDevice)])
    XCTAssertEqual(rows.first?.arrivedItems.value, 1)
    XCTAssertEqual(rows.first?.localAbsence?.items.value, 1)
    XCTAssertEqual(rows.first?.localAbsence?.verified, true)
    XCTAssertNil(rows.first?.verifiedRoot)
    XCTAssertEqual(rows.first?.waitingItems, .zero)
  }

  func testOffKindAndExplicitZeroUseHonestRequiredSetProof() throws {
    let entry = try entry()
    let off = try BackendArrivalW7Progress.rows(inventory: inventory([entry]), entries: [entry], scanComplete: true,
      receipts: [], absences: [(entry, .syncOff)])
    XCTAssertEqual(off.first?.localAbsence?.reason, "sync_off")
    XCTAssertEqual(off.first?.arrivedItems, .zero)
    let empty = try BackendArrivalW7Progress.rows(inventory: inventory([]), entries: [], scanComplete: true,
      receipts: [], absences: [])
    XCTAssertEqual(empty.first?.verifiedRoot, try inventory([]).kinds.first?.root)
    XCTAssertEqual(empty.first?.waitingItems, .zero)
  }

  func testDuplicatePhysicalAndAbsentEvidenceIsRefused() throws {
    let entry = try entry()
    XCTAssertThrowsError(try BackendArrivalW7Progress.rows(inventory: inventory([entry]), entries: [entry],
      scanComplete: true, receipts: [.init(recordId: entry.recordId, versionId: entry.versionId, rawSha256: entry.rawSha256)],
      absences: [(entry, .notOnThisDevice)]))
  }

  func testOffscreenViewValuesUseExistingCloudAndProfileProjection() async throws {
    let fixture = Fixture()
    fixture.pages = [try page(absent: true)]
    let store = NativeArrivalStore(), presentation = NativeArrivalWavePresentation()
    let binding = binding(fixture, owner: fixture.owner(), store: store, presentation: presentation)
    try await binding.start()
    let view = NativeArrivalView(store: store)
    _ = view.body
    XCTAssertEqual(NativeArrivalWords.title, "On this Mac")
    XCTAssertEqual(presentation.profileProgress(Self.device), "Up to date")
    XCTAssertEqual(store.deviceProgress(Self.device)?.name, "Studio Mac")
    binding.stop()
  }

  private func access(_ fixture: Fixture) -> BackendDeckToolsAppAccess {
    .init(caller: { _ in .init(kind: .local) }, knownFolder: { _, folder in folder },
      session: { _, _ in .null }, runnableProject: { _, project in project },
      rpc: { _ in NativeRPCContext(caller: .page, ownerID: "approved-tool", capabilities: ["projects.read"]) },
      authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
  }

  private func call(_ id: String, cancelled: Bool = false) -> BackendMCPCallContext {
    let cancellation = BackendMCPCancellation()
    if cancelled { cancellation.cancel() }
    return .init(sessionID: "synthetic", machineID: "synthetic", projectRoot: nil, attended: true,
      allowedTools: [id], allowedTiers: [.read, .act], cancellation: cancellation)
  }

  func testRestrictedToolsRefuseBeforeReadingAccountTotals() async throws {
    let fixture = Fixture(), owner: BackendArrivalW7Progress
    owner = fixture.owner()
    fixture.pages = [try page()]
    let tools = try owner.tools(access: access(fixture), requireUnrestricted: { _ in throw Failure.denied },
      perform: { action, rpc in fixture.record(action, rpc) })
    let tool = try XCTUnwrap(tools.first { $0.spec.id == "cloud.arrival.status" })
    do { _ = try await tool.handler(call(tool.spec.id), .object([])); XCTFail("Restricted totals") }
    catch { XCTAssertTrue(error is Failure) }
    XCTAssertTrue(fixture.queries.isEmpty)
    XCTAssertTrue(fixture.actions.isEmpty)
  }

  func testApprovedToolActionRetainsRPCAndRechecksScope() async throws {
    let fixture = Fixture(), owner: BackendArrivalW7Progress
    owner = fixture.owner()
    let tools = try owner.tools(access: access(fixture), requireUnrestricted: { _ in
      fixture.lock.withLock { fixture.scopes += 1 }
    }, perform: { action, rpc in fixture.record(action, rpc) })
    let tool = try XCTUnwrap(tools.first { $0.spec.id == "cloud.arrival.provider_sign_in" })
    _ = try await tool.handler(call(tool.spec.id), .object([.init("provider", .string("synthetic"))]))
    XCTAssertEqual(fixture.scopes, 4)
    XCTAssertEqual(fixture.actions, [.providerSignIn(provider: "synthetic")])
    XCTAssertEqual(fixture.rpcOwners, ["approved-tool"])
  }

  func testCancelledToolNeverFetchesOrInvokesAnAction() async throws {
    let fixture = Fixture(), owner: BackendArrivalW7Progress
    owner = fixture.owner()
    let tools = try owner.tools(access: access(fixture), requireUnrestricted: { _ in },
      perform: { action, rpc in fixture.record(action, rpc) })
    XCTAssertEqual(Set(tools.map { $0.spec.id }), BackendArrivalProgressTools.allIDs.subtracting(["cloud.arrival.run_here"]))
    XCTAssertFalse(tools.contains { $0.spec.id.lowercased().contains("bin") })
    let tool = try XCTUnwrap(tools.first { $0.spec.id == "cloud.arrival.open" })
    do { _ = try await tool.handler(call(tool.spec.id, cancelled: true), .object([])); XCTFail("Cancelled tool") }
    catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertTrue(fixture.queries.isEmpty)
    XCTAssertTrue(fixture.actions.isEmpty)
  }

  func testReportingMoreThanOnePageUsesOneSequenceOwner() async throws {
    let fixture = Fixture()
    try await fixture.owner().report(generation: c(7), rows: (0..<201).map { reportRow("kind-\($0)") })
    XCTAssertEqual(fixture.reports.map { $0.rows.count }, [200, 1])
    XCTAssertEqual(fixture.reports.map { $0.reportSeq.value }, [1, 2])
  }

  private struct NoHTTP: ArrivalHTTPPort, BackendCloudAccountHTTP {
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse { throw Failure.denied }
    func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse { throw Failure.denied }
  }

  private func inactiveContext(enabled: Bool) throws -> NativeArrivalWaveContext {
    let configuration = try CloudAccountConfiguration(baseURL: URL(string: "https://arrival.test/v1")!,
      issuer: "https://issuer.test/auth/v1", websiteStartURL: URL(string: "https://site.test/start")!,
      storeAuthURL: URL(string: "https://issuer.test/auth/v1")!, publishableKey: "synthetic-public",
      deviceLabel: "Synthetic", appVersion: "test", environment: .fixture)
    let identity = BackendCloudAccountIdentity(configuration: configuration,
      store: .init(read: { throw Failure.denied }, write: { _ in throw Failure.denied }, remove: { throw Failure.denied }),
      http: NoHTTP())
    let jwk = CloudPublicJWK(kty: "EC", crv: "P-256", x: "synthetic", y: "synthetic")
    let device = CloudDeviceRegistration(deviceId: Self.device, label: "Synthetic Mac", platform: .macos,
      appVersion: "test", signPublicJwk: jwk, wrapPublicJwk: jwk)
    let capabilities = try ArrivalCapabilities(requestId: UUID().uuidString.lowercased(), protocolName: "td-arrival-2",
      enabled: enabled, storageEntitled: true, formats: ["td-bundle-2", "td-index-2"], maxPartBytes: c(1024),
      maxParts: 100, transfersPerDevice: 2, transfersPerAccount: 4, openUploadsPerDevice: 2,
      controlBodyBytes: 4096, storageLimitBytes: c(1000), storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
    let subject = CloudSubject(issuer: configuration.issuer, sub: Self.subject)
    let endpoint = try CloudSyncEndpoint(base: configuration.baseURL, environment: .test, objectHosts: ["arrival.test"])
    let transport = try CloudArrivalTransport(endpoint: endpoint, subject: subject, auth: identity, http: NoHTTP())
    let unlock = BackendArrivalComposition.AccountUnlock(identity: identity, subject: subject, device: device,
      sessionId: "synthetic", capabilities: capabilities, transport: transport, brain: { _ in throw Failure.denied },
      local: BackendCloudSecretsProtectedStore(subject: subject, deviceId: device.deviceId,
        read: { throw Failure.denied }, write: { _ in throw Failure.denied }), approved: { throw Failure.denied })
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("w7-uncreated-" + UUID().uuidString)
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw Failure.denied }, current: { true },
      keyEpoch: { 1 }, disposition: { _ in .required })
    let engine = try BackendArrivalComposition.Engine(subject: subject.sub, directory: directory,
      transport: transport, unlock: unlock, records: records)
    return NativeArrivalWaveContext(shared: .init(subject: subject.sub, device: device, directory: directory,
      capabilities: capabilities, transport: transport, engine: engine, lifetime: .init(), current: { true }),
      identity: identity, configuration: configuration, dataRoot: directory, recordOwners: nil, secretOwners: nil, owners: nil)
  }

  func testNoOwnerFactoryReturnsInertAttachmentWithoutCreatingData() async throws {
    let context = try inactiveContext(enabled: true)
    let attachment = try await TDArrivalW7ProgressFactory.make(context)
    try await attachment.start()
    try await attachment.event("arrival.changed")
    let handled = try await attachment.action(.open, nil)
    XCTAssertFalse(handled)
    let tools = try await attachment.tools(access(Fixture()))
    XCTAssertTrue(tools.isEmpty)
    await attachment.stop()
    XCTAssertFalse(FileManager.default.fileExists(atPath: context.dataRoot.path))
    XCTAssertTrue(attachment.sourceKinds.isEmpty)
    XCTAssertNil(attachment.manual)
  }

  func testDisabledFactoryDoesNoAccountProviderOrServiceWork() async throws {
    let context = try inactiveContext(enabled: false)
    let attachment = try await TDArrivalW7ProgressFactory.make(context)
    try await attachment.start()
    try await attachment.event("hello")
    await attachment.stop()
    XCTAssertEqual(attachment.id, "w7")
    XCTAssertNil(attachment.source)
    XCTAssertNil(attachment.placement)
    XCTAssertFalse(FileManager.default.fileExists(atPath: context.dataRoot.path))
  }


  private actor Gate {
    var began = false
    var waiting: CheckedContinuation<Void, Never>?
    var entered: CheckedContinuation<Void, Never>?
    func hold() async {
      await withCheckedContinuation { continuation in
        began = true
        waiting = continuation
        entered?.resume()
        entered = nil
      }
    }
    func started() async {
      if began { return }
      await withCheckedContinuation { entered = $0 }
    }
    func release() { waiting?.resume(); waiting = nil }
  }

  func testStopCancelsOwnedInFlightServiceRead() async throws {
    let fixture = Fixture(), gate = Gate()
    fixture.pages = [try page()]
    fixture.fetchGate = gate
    let owner = fixture.owner()
    let work = Task { try await owner.read() }
    await gate.started()
    await owner.stop()
    await gate.release()
    do { _ = try await work.value; XCTFail("Stopped read must not return a model") }
    catch { XCTAssertTrue(error is CancellationError) }
  }

  func testMCPCancellationCancelsAReadingOwnerBeforeReturningCounters() async throws {
    let fixture = Fixture(), gate = Gate()
    fixture.pages = [try page()]
    fixture.fetchGate = gate
    let owner = fixture.owner()
    let tools = try owner.tools(access: access(fixture), requireUnrestricted: { _ in },
      perform: { action, rpc in fixture.record(action, rpc) })
    let tool = try XCTUnwrap(tools.first { $0.spec.id == "cloud.arrival.status" })
    let context = call(tool.spec.id)
    let work = Task { try await tool.handler(context, .object([])) }
    await gate.started()
    context.cancellation.cancel()
    await gate.release()
    do { _ = try await work.value; XCTFail("Cancelled counters") }
    catch { XCTAssertTrue(error is CancellationError) }
    await owner.stop()
  }

  func testNamedDeviceResolvesBeforeAuthenticatedProgressRead() async throws {
    let fixture = Fixture()
    fixture.pages = [try page()]
    let owner = fixture.owner()
    let tools = try owner.tools(access: access(fixture), requireUnrestricted: { _ in },
      perform: { action, rpc in fixture.record(action, rpc) })
    let tool = try XCTUnwrap(tools.first { $0.spec.id == "cloud.arrival.status" })
    _ = try await tool.handler(call(tool.spec.id), .object([.init("device", .string("Studio Mac"))]))
    XCTAssertEqual(fixture.queries.first?.0, Self.device)
  }

  func testEmptyCatalogStillSendsAnExplicitSignedReport() async throws {
    let fixture = Fixture()
    try await fixture.owner().report(generation: c(7), rows: [])
    XCTAssertEqual(fixture.reports.count, 1)
    XCTAssertTrue(try XCTUnwrap(fixture.reports.first).rows.isEmpty)
    XCTAssertEqual(fixture.reports.first?.reportSeq.value, 1)
  }

  func testNewVerifiedGenerationSupersedesUndeliveredOldReport() async throws {
    let fixture = Fixture(), owner: BackendArrivalW7Progress
    owner = fixture.owner()
    fixture.failSubmit = true
    do { try await owner.report(generation: c(7), rows: [reportRow()]); XCTFail("Expected delivery failure") } catch {}
    fixture.failSubmit = false
    try await owner.report(generation: c(8), rows: [reportRow()])
    XCTAssertEqual(fixture.reports.map { $0.generation.value }, [7, 8])
    XCTAssertEqual(fixture.reports.map { $0.reportSeq.value }, [1, 2])
  }

  func testServerHighWaterDoesNotAcknowledgeIgnoredEvidence() async throws {
    let fixture = Fixture()
    fixture.answerHighWater = try c(40)
    try await fixture.owner().report(generation: c(7), rows: [reportRow()])
    XCTAssertEqual(fixture.reports.map { $0.reportSeq.value }, [1, 41])
    XCTAssertEqual(fixture.reports[0].rows, fixture.reports[1].rows)
    XCTAssertNotEqual(fixture.reports[0].requestId, fixture.reports[1].requestId)
  }

}
