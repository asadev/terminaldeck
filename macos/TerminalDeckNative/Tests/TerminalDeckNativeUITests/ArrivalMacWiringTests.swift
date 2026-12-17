import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

/// The actual app account/transport composition. Only the outside service is substituted;
/// identity signing and capability admission execute the same code as the shipped app.
@Suite(.serialized)
struct ArrivalAppWiringTests {
  private static let subject = "33333333-3333-4333-8333-333333333333"

  @Test func preDiscoveryLocalLaunchKeepsTheOffServicePathInert() async throws {
    let fixture = try await Fixture.make()
    try await fixture.coordinator.beforeLocalSession()
    try await fixture.coordinator.beforeLocalSession()
    #expect(await fixture.service.paths == ["/v1/arrival/capabilities"])
    #expect(await fixture.coordinator.composition.engine == nil)
    await fixture.coordinator.stop()
  }

  private actor AdmissionGate {
    var entered = false
    var observer: CheckedContinuation<Void, Never>?
    var waiter: CheckedContinuation<Void, Never>?
    func hold() async {
      entered = true; observer?.resume(); observer = nil
      await withCheckedContinuation { waiter = $0 }
    }
    func started() async {
      if entered { return }
      await withCheckedContinuation { observer = $0 }
    }
    func release() { waiter?.resume(); waiter = nil }
  }

  @Test func constructionAdmissionIsSharedBeforeTheReceivePass() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let gate = AdmissionGate(), io = OwnerIO()
    let fixture = try await Fixture.make(answer: .enabled, live: { _, registration, service in
      var live = try await Self.live(root: root, registration: registration, service: service, io: io)
      live.attachments = { _ in await gate.hold() }
      return live
    })
    let composition = await fixture.coordinator.composition
    let discovery = Task { try await composition.discover() }
    await gate.started()
    #expect(await composition.engine == nil)
    let admission = Task { try await composition.waitForEngine() }
    await gate.release()
    _ = try await discovery.value
    let engine = try #require(try await admission.value)
    #expect(await composition.engine === engine)
    #expect(await engine.catalog == nil)
    await fixture.coordinator.stop()
  }

  @Test func stoppingConstructionWakesAdmissionAndRejectsTheLateEngine() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let gate = AdmissionGate(), io = OwnerIO()
    let fixture = try await Fixture.make(answer: .enabled, live: { _, registration, service in
      var live = try await Self.live(root: root, registration: registration, service: service, io: io)
      live.attachments = { _ in await gate.hold() }
      return live
    })
    let composition = await fixture.coordinator.composition
    let discovery = Task { try await composition.discover() }
    await gate.started()
    let admission = Task { try await composition.waitForEngine() }
    await composition.stop()
    await #expect(throws: CancellationError.self) { _ = try await admission.value }
    await gate.release()
    await #expect(throws: (any Error).self) { _ = try await discovery.value }
    #expect(await composition.engine == nil)
    await fixture.coordinator.stop()
  }

  @Test @MainActor func serviceOffIsInvisibleAndMakesNoContentOrKeyCall() async throws {
    let fixture = try await Fixture.make()
    #expect(await fixture.service.paths.isEmpty)
    #expect(!NativeArrivalStore.shared.attached)
    #expect(try await fixture.coordinator.composition.discover() == .legacy)
    #expect(try await fixture.coordinator.composition.discover() == .legacy)
    #expect(await fixture.service.paths == ["/v1/arrival/capabilities"])
    #expect(!NativeArrivalStore.shared.attached)
    #expect(NativeArrivalStore.shared.model == nil)
    #expect(fixture.store.value.withLock { $0.writes } == 1, "Only the synthetic sign-in was saved")
    let transport = await fixture.coordinator.composition.transport
    await #expect(throws: ArrivalFailure.featureDisabled) { _ = try await transport.changes(after: .zero) }
    #expect(await fixture.service.paths == ["/v1/arrival/capabilities"])
    await fixture.coordinator.stop()
  }

  @Test func enabledServiceNeedsNoClientPreferenceOrBuildFlag() async throws {
    let fixture = try await Fixture.make(answer: .enabled)
    let state = try await fixture.coordinator.composition.discover()
    guard case .available(let capabilities) = state else { Issue.record("Expected negotiated capability"); return }
    #expect(capabilities.unlock.policyVersion?.value == 7)
    #expect(capabilities.unlock.brainEpoch == 3)
    #expect(capabilities.storageLimitBytes.value == 1_000_000)
    #expect(await fixture.service.validProofs == 1)
    await fixture.coordinator.stop()
  }

  @Test func theSharedFactoryStillRefusesProductionInATestProcess() async throws {
    let fixture = try await Fixture.make()
    let configuration = try CloudAccountConfiguration(baseURL: URL(string: CloudWire.productionBase)!,
      issuer: CloudWire.issuer, websiteStartURL: URL(string: "https://terminaldeck.dev/api/store/cloud/start")!,
      storeAuthURL: URL(string: CloudWire.issuer)!, publishableKey: "fixture-public", deviceLabel: "Fixture",
      appVersion: "fixture", environment: .production)
    let session = try await fixture.identity.credentials(), registration = try await fixture.identity.deviceRegistration()
    #expect(throws: CloudFailure.unsafeConfiguration) {
      _ = try NativeCloudApplication.arrival(configuration: configuration, identity: fixture.identity,
        session: session, registration: registration, http: fixture.service)
    }
    #expect(await fixture.service.paths.isEmpty)
    await fixture.coordinator.stop()
  }

  @Test(arguments: [Service.Answer.free, .disabled, .unsupported])
  private func freeDisabledAndUnsupportedAnswersCannotActivateContent(_ answer: Service.Answer) async throws {
    let fixture = try await Fixture.make(answer: answer)
    #expect(try await fixture.coordinator.composition.discover() == .legacy)
    let transport = await fixture.coordinator.composition.transport
    await #expect(throws: ArrivalFailure.featureDisabled) { _ = try await transport.changes(after: .zero) }
    #expect(await fixture.service.paths == ["/v1/arrival/capabilities"])
    await fixture.coordinator.stop()
  }

  @Test func malformedAnswerIsUnavailableAndCannotBecomeAnEmptyCloud() async throws {
    let fixture = try await Fixture.make(answer: .malformed)
    await #expect(throws: (any Error).self) { _ = try await fixture.coordinator.composition.discover() }
    #expect(await fixture.coordinator.composition.state == .unavailable)
    let transport = await fixture.coordinator.composition.transport
    await #expect(throws: ArrivalFailure.featureDisabled) { _ = try await transport.changes(after: .zero) }
    await fixture.coordinator.stop()
  }

  @Test func simultaneousDiscoverySharesOneAuthenticatedRequest() async throws {
    let fixture = try await Fixture.make(answer: .enabled, held: true)
    let first = Task { try await fixture.coordinator.composition.discover() }
    await fixture.service.waitUntilRequested()
    let second = Task { try await fixture.coordinator.composition.discover() }
    await fixture.service.release()
    let firstAnswer = try await first.value, secondAnswer = try await second.value
    #expect(firstAnswer == secondAnswer)
    #expect(await fixture.service.validProofs == 1)
    await fixture.coordinator.stop()
  }

  @Test func signOutDuringDiscoveryCannotAttachTheOldAccount() async throws {
    let fixture = try await Fixture.make(answer: .enabled, held: true)
    let work = Task { try await fixture.coordinator.composition.discover() }
    await fixture.service.waitUntilRequested()
    await fixture.coordinator.stop()
    // The local stand-in deliberately ignores task cancellation until released.
    await fixture.service.release()
    await #expect(throws: (any Error).self) { _ = try await work.value }
    #expect(await fixture.coordinator.composition.state == .stopped)
    let transport = await fixture.coordinator.composition.transport
    await #expect(throws: (any Error).self) { _ = try await transport.capabilities() }
    #expect(await fixture.service.paths.count == 1)
  }

  @Test func accountSwitchWhileAwaitingHTTPRejectsTheOldAnswer() async throws {
    let fixture = try await Fixture.make(answer: .enabled, held: true)
    let work = Task { try await fixture.coordinator.composition.discover() }
    await fixture.service.waitUntilRequested()
    try await fixture.identity.install(Fixture.session(sub: "44444444-4444-4444-8444-444444444444"))
    await fixture.service.release()
    await #expect(throws: (any Error).self) { _ = try await work.value }
    #expect(await fixture.coordinator.composition.state == .unavailable)
    #expect(fixture.store.value.withLock { $0.writes } == 2, "No root, reset or replacement identity was written")
    await fixture.coordinator.stop()
  }

  @Test func serviceOffMayBeRefreshedOnReconnectWithoutPolling() async throws {
    let fixture = try await Fixture.make()
    #expect(try await fixture.coordinator.composition.discover() == .legacy)
    await fixture.service.set(.enabled)
    #expect(try await fixture.coordinator.composition.discover() == .legacy)
    let refreshed = try await fixture.coordinator.composition.discover(refresh: true)
    guard case .available = refreshed else { Issue.record("Reconnect must discover service enablement"); return }
    #expect(await fixture.service.paths.count == 2)
    await fixture.coordinator.stop()
  }

  @Test func escrowOffRemainsASeparateGateEvenWithContentEnabled() async throws {
    let fixture = try await Fixture.make(answer: .enabled)
    _ = try await fixture.coordinator.composition.discover()
    let transport = await fixture.coordinator.composition.transport
    let request = ArrivalReleaseRequest(requestId: UUID().uuidString.lowercased(), storageClass: .secrets,
      epoch: 2, expectedPolicyVersion: try .init(7), targetKeyHash: String(repeating: "a", count: 64), signature: "")
    await #expect(throws: ArrivalFailure.featureDisabled) { _ = try await transport.release(request) }
    #expect(await fixture.service.paths == ["/v1/arrival/capabilities"])
    await fixture.coordinator.stop()
  }

  private struct Saved: Sendable { var text: String?; var writes = 0 }
  @Test func offServiceDoesNotOpenTheRealProtectedStoreOrResolveAnySource() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let io = OwnerIO()
    let fixture = try await Fixture.make(live: { _, registration, service in
      try await Self.live(root: root, registration: registration, service: service, io: io)
    })
    let before = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
    #expect(try await fixture.coordinator.composition.discover() == .legacy)
    #expect(await fixture.coordinator.composition.engine == nil)
    #expect(io.counts.withLock { $0 } == [0, 0, 0])
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == before)
    await fixture.coordinator.stop()
  }

  @Test func enabledAssemblyConnectsTheActualSeatAndSettingsJournals() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let io = OwnerIO()
    let fixture = try await Fixture.make(answer: .enabled, live: { _, registration, service in
      try await Self.live(root: root, registration: registration, service: service, io: io)
    })
    _ = try await fixture.coordinator.composition.discover()
    let engine = try #require(await fixture.coordinator.composition.engine)
    let seats = try await engine.inventory(kind: "seats", projectId: nil)
    let settings = try await engine.inventory(kind: "settings", projectId: nil)
    #expect(seats.count > 0)
    #expect(settings.count > 0)
    #expect(io.counts.withLock { $0[0] } == 1)
    #expect(await fixture.service.paths == ["/v1/arrival/capabilities"])
    let seatSnapshot = try await engine.records.snapshot(projectId: nil, kind: "seats")
    var hasSeat = false
    for try await row in seatSnapshot.entries {
      if row.recordId == "agent:synthetic-seat" { hasSeat = true }
    }
    #expect(hasSeat)
    let snapshot = try await engine.records.snapshot(projectId: nil, kind: "settings")
    var font: ArrivalEntry?
    for try await row in snapshot.entries {
      if row.recordId == "setting:appearance.terminalFontSize" { font = row }
    }
    let entry = try #require(font)
    #expect(entry.payload.raw["value"].number == 18)
    let registration = try await fixture.identity.deviceRegistration()
    let closed = BackendArrivalComposition.Records(resolve: { kind, _ in io.sources.withLock { $0[kind] ?? [] } },
      current: { true }, keyEpoch: { 3 }, disposition: { _ in .required })
    try await closed.verifiedOrigin(.init(deviceId: registration.deviceId, sequence: .zero))
    try await closed.stage(entry: entry)
    try await closed.write(entry: entry, offset: .zero, bytes: CloudArrivalWire.encode(entry.payload))
    await #expect(throws: ArrivalReceiveFailure.unsupportedPlacement) {
      _ = try await closed.verifyAndCommit(entry: entry)
    }
    await closed.finishedIndex()
    await fixture.coordinator.stop()
    await #expect(throws: (any Error).self) { _ = try await engine.inventory(kind: "settings", projectId: nil) }
  }

  @Test func missingSecretMetadataWaitsWithoutResetAndBrainStillOpens() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let io = OwnerIO()
    let fixture = try await Fixture.make(answer: .enabled, live: { _, registration, service in
      try await Self.live(root: root, registration: registration, service: service, io: io)
    })
    _ = try await fixture.coordinator.composition.discover()
    let engine = try #require(await fixture.coordinator.composition.engine)
    await #expect(throws: ArrivalUnlockFailure.missingRecoveryMetadata) {
      _ = try await engine.unlock.rootKey(storageClass: .secrets, keyEpoch: 2)
    }
    let brain = try await engine.unlock.rootKey(storageClass: .brain, keyEpoch: 3)
    #expect(brain.count == 32)
    #expect(io.counts.withLock { $0[2] } == 0)
    #expect(await fixture.service.paths == ["/v1/arrival/capabilities"])
    await fixture.coordinator.stop()
  }

  @Test func productionCompositionPlacesMemorySeatsAndSettingsWithWriterLifetime() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let donorIO = OwnerIO(), receiverIO = OwnerIO()
    let donor = try await Fixture.make(answer: .enabled, live: { _, registration, service in
      try await Self.live(root: root.appendingPathComponent("donor"), registration: registration, service: service,
        io: donorIO, memory: true)
    })
    let recipient = try await Fixture.make(answer: .enabled, live: { _, registration, service in
      try await Self.live(root: root.appendingPathComponent("recipient"), registration: registration, service: service,
        io: receiverIO, memory: true, seed: false)
    })
    _ = try await donor.coordinator.composition.discover()
    _ = try await recipient.coordinator.composition.discover()
    let source = try #require(await donor.coordinator.composition.engine)
    let target = try #require(await recipient.coordinator.composition.engine)
    let registration = try await donor.identity.deviceRegistration()
    for kind in ["memory", "seats", "settings"] {
      let snapshot = try await source.records.snapshot(projectId: nil, kind: kind)
      var placed = 0
      try await target.records.verifiedOrigin(.init(deviceId: registration.deviceId, sequence: .zero))
      var entries: [ArrivalEntry] = []
      for try await entry in snapshot.entries { entries.append(entry) }
      for entry in entries.sorted(by: {
        let left = BackendArrivalRecords.placementOrder($0), right = BackendArrivalRecords.placementOrder($1)
        return left == right ? [$0.kind, $0.recordId, $0.versionId].lexicographicallyPrecedes([$1.kind, $1.recordId, $1.versionId]) : left < right
      }) {
        try await target.records.stage(entry: entry)
        try await target.records.write(entry: entry, offset: .zero, bytes: CloudArrivalWire.encode(entry.payload))
        let receipt = try await target.records.verifyAndCommit(entry: entry)
        #expect(receipt.rawSha256 == entry.rawSha256)
        placed += 1
      }
      await target.records.finishedIndex()
      #expect(placed > 0, "The real composition must place each account-level kind")
      #expect(try await target.inventory(kind: kind, projectId: nil).count > 0)
    }
    let placed = try String(contentsOf: root.appendingPathComponent("recipient/Memory/hoot/notes/arrival.md"), encoding: .utf8)
    let sourceText = try String(contentsOf: root.appendingPathComponent("donor/Memory/hoot/notes/arrival.md"), encoding: .utf8)
    #expect(NativeCloudContentsModel.shownText(placed).trimmingCharacters(in: .whitespacesAndNewlines)
      == NativeCloudContentsModel.shownText(sourceText).trimmingCharacters(in: .whitespacesAndNewlines))
    #expect(NativeCloudContentsModel.shownText(placed).contains("# Synthetic arrival memory"))
    await donor.coordinator.stop(); await recipient.coordinator.stop()
    await donorIO.memory.withLock { $0 }?.close()
    await receiverIO.memory.withLock { $0 }?.close()
  }

  @Test func negotiatedEngineResumeReadsTheAuthenticatedAccountCatalogWithoutCapturingUnknownAsZero() async throws {
    let root = try Self.scratch(); defer { try? FileManager.default.removeItem(at: root) }
    let io = OwnerIO()
    let fixture = try await Fixture.make(answer: .enabled, live: { _, registration, service in
      try await Self.live(root: root, registration: registration, service: service, io: io)
    })
    _ = try await fixture.coordinator.composition.discover()
    let engine = try #require(await fixture.coordinator.composition.engine)
    try await engine.resume()
    let runner = try #require(await engine.catalogRunner)
    #expect(await runner.state == .unknown)
    #expect(await engine.catalog == nil)
    #expect(await fixture.service.paths == ["/v1/arrival/capabilities", "/v1/arrival/indexes"])
    #expect(await fixture.service.validProofs == 2)
    #expect(io.counts.withLock { $0[1] } == 0)
    await fixture.coordinator.stop()
    #expect(await runner.state == .stopped)
  }

  @Test func accountSwitchRevokesTheActualWriterAuthority() async throws {
    let fixture = try await Fixture.make(answer: .enabled)
    let session = try await fixture.identity.credentials()
    let lifetime = try await fixture.identity.arrivalWriteLifetime(subject: session.user.id,
      sessionId: BackendArrivalComposition.sessionId(session))
    try lifetime.check()
    try await fixture.identity.install(Fixture.session(sub: "44444444-4444-4444-8444-444444444444"))
    #expect(throws: CancellationError.self) { try lifetime.withMutation { Issue.record("Revoked writer ran") } }
    await fixture.coordinator.stop()
  }

  @Test func aStoppedCompositionGetsAFreshWriterLifetimeForTheSameAuthenticatedSession() async throws {
    let fixture = try await Fixture.make()
    let session = try await fixture.identity.credentials()
    let id = try BackendArrivalComposition.sessionId(session)
    let old = try await fixture.identity.arrivalWriteLifetime(subject: session.user.id, sessionId: id)
    old.invalidate()
    let next = try await fixture.identity.arrivalWriteLifetime(subject: session.user.id, sessionId: id)
    #expect(old !== next)
    #expect(throws: CancellationError.self) { try old.check() }
    try next.check()
    await fixture.coordinator.stop()
  }

  private static func scratch() throws -> URL {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().appendingPathComponent(".arrival-app-wiring-scratch/" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root.resolvingSymlinksInPath()
  }

  private final class OwnerIO: Sendable {
    let counts = Mutex([0, 0, 0])
    let protected = Mutex<Data?>(nil)
    let sources = Mutex<[String: [BackendArrivalRecords.Source]]>([:])
    let memory = Mutex<DeckMemoryStore?>(nil)
  }

  private static func live(root: URL, registration: CloudDeviceRegistration, service: Service, io: OwnerIO, memory: Bool = false, seed: Bool = true) async throws -> NativeArrivalLive {
    let subject = CloudSubject(issuer: "https://issuer.test/auth/v1", sub: ArrivalAppWiringTests.subject)
    let hash = NativeCloudApplication.subjectHash(issuer: subject.issuer, userId: subject.sub)
    let cloud = root.appendingPathComponent("cloud", isDirectory: true)
    let settings = BackendAppSettingsStore(userData: root.appendingPathComponent("data"), writable: true)
    if seed { _ = try await settings.patch(.object([.init("appearance.terminalFontSize", .number(18))])) }
    let kinds = try #require(try BackendCloudKinds.make(enabledRows: ["I21"], cloudFolder: cloud,
      subjectHash: hash, deviceId: registration.deviceId, serviceTime: { 1_800_000_000_000 },
      taskStore: nil, projects: { [] }, appSettings: settings, state: nil, every: nil))
    let roster = try BackendTaskConfiguration(persistence: .init(directory: root.appendingPathComponent("agents"), ownership: .exclusive))
    try await roster.start()
    if seed {
      _ = try await roster.saveAgent(.object([.init("id", .string("synthetic-seat")), .init("name", .string("Synthetic seat")),
        .init("provider", .string("claude")), .init("instructions", .string("Use the synthetic files."))]))
    }
    let records = try #require(try BackendCloudLeanRecords.make(enabledRows: ["I10"], cloudFolder: cloud,
      subjectHash: hash, deviceId: registration.deviceId, serviceTime: { 1_800_000_000_000 }, registry: nil,
      roster: roster, firstArrivalConfirmed: { true }, fullAccess: { true }, every: nil))
    if memory {
      let memoryRoot = root.appendingPathComponent("Memory")
      let store = try await DeckMemoryStore.open(root: memoryRoot, dataRoot: root, embedder: nil, watch: false)
      let state = cloud.appendingPathComponent(hash + "/memory")
      try await store.cloudResumeCapture(stateRoot: state)
      await store.cloudSetDevice(registration.deviceId)
      await store.cloudSetClock { 1_800_000_000_000 }
      if seed {
        let file = memoryRoot.appendingPathComponent("hoot/notes/arrival.md")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("# Synthetic arrival memory\n".utf8).write(to: file)
        try await store.cloudCaptureChangedFiles(paths: ["hoot/notes/arrival.md"])
      }
      io.memory.withLock { $0 = store }
      let source = try BackendArrivalRecords.memory(store: store, deviceId: registration.deviceId, row: "I01",
        snapshotRoot: state.appendingPathComponent("snapshots"), keyEpoch: 3)
      io.sources.withLock { $0["memory"] = [source] }
    }
    let brain = BackendCloudAccountBrainKeys { try await service.brainKey(epoch: $0) }
    return NativeArrivalLive(directory: cloud.appendingPathComponent(hash + "/arrival", isDirectory: true),
      brain: { try await brain.key(epoch: $0) }, secrets: {
        io.counts.withLock { $0[0] += 1 }
        return BackendCloudSecretsProtectedStore(subject: subject, deviceId: registration.deviceId,
          read: { io.protected.withLock { $0 } }, write: { bytes in
            io.counts.withLock { $0[2] += 1 }; io.protected.withLock { $0 = bytes }
          }, archiveRead: { _ in nil })
      }, approved: { await service.approved }, records: { kind, epoch in
        io.counts.withLock { $0[1] += 1 }
        let sources: [BackendArrivalRecords.Source]
        switch kind {
        case "seats": sources = [try #require(try records.arrivalSeats(keyEpoch: epoch))]
        case "settings": sources = [try #require(try kinds.arrivalSettings(keyEpoch: epoch))]
        case "memory": sources = io.sources.withLock { $0["memory"] ?? [] }
        default: throw ArrivalFailure.unavailable
        }
        io.sources.withLock { $0[kind] = sources }
        return sources
      }, disposition: { _ in .required })
  }
  private final class SavedStore: Sendable {
    let value = Mutex(Saved())
  }
  private struct Fixture: Sendable {
    let coordinator: NativeArrivalCoordinator
    let service: Service
    let identity: BackendCloudAccountIdentity
    let store: SavedStore

    static func make(answer: Service.Answer = .off, held: Bool = false,
      live: (@Sendable (BackendCloudAccountIdentity, CloudDeviceRegistration, Service) async throws -> NativeArrivalLive)? = nil) async throws -> Self {
      let configuration = try CloudAccountConfiguration(baseURL: URL(string: "https://arrival.test/v1")!,
        issuer: "https://issuer.test/auth/v1", websiteStartURL: URL(string: "https://site.test/start")!,
        storeAuthURL: URL(string: "https://issuer.test/auth/v1")!, publishableKey: "fixture-public",
        deviceLabel: "Fixture computer", appVersion: "fixture", environment: .fixture)
      let store = SavedStore()
      let identity = BackendCloudAccountIdentity(configuration: configuration,
        store: .init(read: { store.value.withLock { $0.text } }, write: { value in store.value.withLock { $0.text = value; $0.writes += 1 } },
          remove: { store.value.withLock { $0.text = nil } }), http: NoAccountHTTP())
      let session = try session()
      try await identity.install(session)
      let registration = try await identity.deviceRegistration()
      let service = Service(answer: answer, held: held, registration: registration)
      let owners = try await live?(identity, registration, service)
      let coordinator = try NativeCloudApplication.arrival(configuration: configuration, identity: identity,
        session: session, registration: registration, http: service, live: owners)
      return .init(coordinator: coordinator, service: service, identity: identity, store: store)
    }

    static func session(sub: String = ArrivalAppWiringTests.subject) throws -> CloudAuthSession {
      let now = Int64(Date().timeIntervalSince1970)
      let claims = CloudValue(.object([.init("iss", .string("https://issuer.test/auth/v1")), .init("sub", .string(sub)),
        .init("role", .string("authenticated")), .init("aud", .string("authenticated")),
        .init("iat", .number(Double(now))), .init("exp", .number(Double(now + 3600))),
        .init("session_id", .string("55555555-5555-4555-8555-555555555555"))]))
      return .init(accessToken: "fixture." + BackendCloudAccountIdentity.base64(try CloudWire.canonical(claims)) + ".fixture",
        refreshToken: "synthetic-refresh", expiresAt: (now + 3600) * 1000,
        user: .init(id: sub, displayName: "Fixture"), capabilities: .closed)
    }
  }

  private struct NoAccountHTTP: BackendCloudAccountHTTP {
    func send(_ request: BackendCloudAccountRequest) async throws -> BackendCloudAccountResponse {
      Issue.record("Unexpected account network request")
      throw CloudFailure.unavailable
    }
  }

  private actor Service: ArrivalHTTPPort {
    enum Answer: Equatable, Sendable { case off, enabled, free, disabled, unsupported, malformed }
    private var answer: Answer
    private var held: Bool
    private let registration: CloudDeviceRegistration
    private var requested: [CheckedContinuation<Void, Never>] = []
    private var releases: [CheckedContinuation<Void, Never>] = []
    private(set) var paths: [String] = []
    private(set) var validProofs = 0
    let approved = true
    func brainKey(epoch: Int) throws -> Data {
      guard epoch == 3 else { throw ArrivalUnlockFailure.missingRoot }
      return Data(repeating: 9, count: 32)
    }

    init(answer: Answer, held: Bool, registration: CloudDeviceRegistration) {
      self.answer = answer; self.held = held; self.registration = registration
    }
    func set(_ answer: Answer) { self.answer = answer }
    func waitUntilRequested() async {
      if !paths.isEmpty { return }
      await withCheckedContinuation { requested.append($0) }
    }
    func release() { held = false; releases.forEach { $0.resume() }; releases = [] }
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      paths.append(request.url?.path ?? "")
      requested.forEach { $0.resume() }; requested = []
      #expect(request.url?.host == "arrival.test")
      #expect(request.httpMethod == "GET")
      #expect(["/v1/arrival/capabilities", "/v1/arrival/indexes"].contains(request.url?.path ?? ""))
      #expect(maximumResponseBytes == CloudArrivalWire.maximumControlBytes)
      let id = try #require(request.value(forHTTPHeaderField: "X-TD-Request"))
      let time = try #require(request.value(forHTTPHeaderField: "X-TD-Time"))
      let signature = try #require(request.value(forHTTPHeaderField: "X-TD-Signature"))
      let path = (request.url?.path ?? "") + (request.url?.query.map { "?" + $0 } ?? "")
      let bytes = Data("TD-CLOUD-1\nGET\n\(path)\n\(time)\n\(id)\n\(CloudSecretsCrypto.hash(Data()))".utf8)
      try CloudSecretsCrypto.verify(signature, bytes: bytes, key: registration.signPublicJwk)
      #expect(request.value(forHTTPHeaderField: "X-TD-Device") == registration.deviceId)
      #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true)
      validProofs += 1
      if request.url?.path == "/v1/arrival/indexes" {
        let detail = ArrivalErrorDetail(code: "not_found", retryable: false, requestId: id)
        let body = CloudValue(.object([.init("error", try NativeRPCValue.parseJSON(CloudArrivalWire.encode(detail)))]))
        return .init(status: 404, body: try CloudArrivalWire.encode(body))
      }
      if held { await withCheckedContinuation { releases.append($0) } }
      if answer == .off { return .init(status: 404, body: Data()) }
      if answer == .malformed { return .init(status: 200, body: Data("{}".utf8)) }
      let capabilities = ArrivalCapabilities(requestId: id, protocolName: CloudArrivalWire.protocolName,
        enabled: answer != .disabled, storageEntitled: answer != .free,
        formats: answer == .unsupported ? ["unknown-format"] : [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
        maxPartBytes: try .init(67_108_864), maxParts: 10_000, transfersPerDevice: 8,
        transfersPerAccount: 32, openUploadsPerDevice: 16, controlBodyBytes: 4_194_304,
        storageLimitBytes: try .init(1_000_000), storedBytes: .zero, reservedBytes: .zero,
        unlock: .init(mode: "account", epoch: 2, brainEpoch: 3, escrowReady: false, policyVersion: try .init(7)))
      return .init(status: 200, body: try CloudArrivalWire.encode(capabilities))
    }
  }
}
