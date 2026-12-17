import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

final class ArrivalG45Tests: XCTestCase, @unchecked Sendable {
  private typealias Evidence = BackendArrivalProviderEvidence
  private typealias SignIns = BackendArrivalProgramSignIns

  private final class Commands: BackendAppSessionCommandExecuting, @unchecked Sendable {
    private let lock = NSLock()
    private var result = BackendAppSessionCommandResult(stdout: "Not logged in", exitCode: 1)
    private var runs = 0
    private var suspended: (@Sendable () async -> Void)?
    func answer(_ result: BackendAppSessionCommandResult) { lock.withLock { self.result = result } }
    func pause(_ work: @escaping @Sendable () async -> Void) { lock.withLock { suspended = work } }
    var count: Int { lock.withLock { runs } }
    func run(_ command: String, arguments: [String], environment: [String: String], cwd: String,
      timeoutMilliseconds: Int, maximumBytes: Int) async -> BackendAppSessionCommandResult {
      let next = lock.withLock { runs += 1; return (result, suspended) }
      await next.1?()
      return next.0
    }
    func detach(_ command: String, arguments: [String], environment: [String: String], cwd: String) async throws {
      throw CloudFailure.unavailable
    }
  }

  private actor Gate {
    private var entered = false
    private var released = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var exit: CheckedContinuation<Void, Never>?
    func pause() async {
      entered = true
      arrival?.resume(); arrival = nil
      if !released { await withCheckedContinuation { exit = $0 } }
    }
    func wait() async {
      if !entered { await withCheckedContinuation { arrival = $0 } }
    }
    func release() { released = true; exit?.resume(); exit = nil }
  }

  private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var metadata: [NativeRPCContext] = []
    private var mutations: [NativeRPCContext] = []
    private var denied = false
    func deny() { lock.withLock { denied = true } }
    func read(_ rpc: NativeRPCContext) throws {
      try lock.withLock {
        guard !denied else { throw NativeRPCError(code: "not-granted", message: "Fixture authority revoked") }
        metadata.append(rpc)
      }
    }
    func mutate(_ rpc: NativeRPCContext) throws {
      try lock.withLock {
        guard !denied else { throw NativeRPCError(code: "not-granted", message: "Fixture authority revoked") }
        mutations.append(rpc)
      }
    }
    var reads: [NativeRPCContext] { lock.withLock { metadata } }
    var writes: [NativeRPCContext] { lock.withLock { mutations } }
  }

  private final class Launches: @unchecked Sendable {
    private let lock = NSLock()
    private var launches: [(String, [String], [String: String])] = []
    func start(profile: BackendAccountProfile, provider: String, arguments: [String],
      environment: [String: String]) -> BackendAccountSignInFlow {
      lock.withLock { launches.append((provider, arguments, environment)) }
      // This is the injected process boundary. No NativeChild or vendor runs.
      return BackendAccountSignInFlow(profileID: profile.id, provider: provider)
    }
    var count: Int { lock.withLock { launches.count } }
    var lastEnvironment: [String: String] { lock.withLock { launches.last?.2 ?? [:] } }
    var lastArguments: [String] { lock.withLock { launches.last?.1 ?? [] } }
  }

  /// One scratch profile and its durable, synthetic provider receipt. Profile
  /// changes and receipt changes share this owner's reservation with launch.
  private final class Scratch: BackendAppAccountSignInDependencies, BackendArrivalProviderCredentialOwning, @unchecked Sendable {
    private struct Receipt: Codable {
      let provider: String
      let profile: String
      let revision: String
      let kind: String
    }
    let configuration: BackendAccountConfiguration
    let root: URL
    let receiptFile: URL
    private let lock = NSLock()
    private var value: BackendAccountProfile
    private var lookups = 0
    private var unavailable = false
    private var evidenceFailure = false
    private var owned = true

    init(provider: String = "codex", system: Bool = false) throws {
      root = FileManager.default.temporaryDirectory.appendingPathComponent("ArrivalG45-" + UUID().uuidString.lowercased(),
        isDirectory: true).resolvingSymlinksInPath()
      let home = root.appendingPathComponent("home", isDirectory: true)
      try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
      configuration = try .init(dataDirectory: root.appendingPathComponent("data"), homeDirectory: home,
        appName: "ArrivalG45Fixture", appID: "ArrivalG45Fixture", helperExecutable: root.appendingPathComponent("unused-helper"),
        inheritedEnvironment: ["ANTHROPIC_API_KEY": "synthetic-key", "OPENAI_API_KEY": "synthetic-key"])
      let id = system ? BackendAccountProfile.systemID(provider) : "fixture-profile"
      let directory = system ? home.appendingPathComponent("." + provider) : root.appendingPathComponent("profile")
      value = .init(id: id, name: "Fixture login", provider: provider, configDir: directory.path, system: system,
        color: "--accent", createdAt: 1)
      receiptFile = root.appendingPathComponent("provider-receipt.json")
      try writeReceipt(kind: .machineBoundRotating)
    }
    func remove() throws { try FileManager.default.removeItem(at: root) }
    var profile: BackendAccountProfile { lock.withLock { value } }
    var reads: Int { lock.withLock { lookups } }
    func failLookup() { lock.withLock { unavailable = true } }
    func failEvidence() { lock.withLock { evidenceFailure = true } }
    func setOwned(_ value: Bool) { lock.withLock { owned = value } }
    func changeProfile() { lock.withLock { value.configDir = root.appendingPathComponent("changed-profile").path } }
    func writeReceipt(kind: Evidence.Credential.Kind, provider: String? = nil, profile: String? = nil,
      revision: String = "provider-original-1") throws {
      try lock.withLock {
        let name: String
        switch kind {
        case .portable: name = "portable"
        case .machineBoundRotating: name = "machineBoundRotating"
        case .notRequired: name = "notRequired"
        case .unavailable: name = "unavailable"
        }
        try JSONEncoder().encode(Receipt(provider: provider ?? value.provider,
          profile: profile ?? value.id, revision: revision, kind: name)).write(to: receiptFile, options: .atomic)
      }
    }
    private func credentialLocked() throws -> Evidence.Credential {
      let receipt = try JSONDecoder().decode(Receipt.self, from: Data(contentsOf: receiptFile))
      let kind: Evidence.Credential.Kind
      switch receipt.kind {
      case "portable": kind = .portable
      case "machineBoundRotating": kind = .machineBoundRotating
      case "notRequired": kind = .notRequired
      default: kind = .unavailable
      }
      return .init(provider: receipt.provider, profileId: receipt.profile, revision: receipt.revision, kind: kind, state: .signedOut)
    }
    func arrivalCredential(profile: BackendAccountProfile, rpc: NativeRPCContext,
      scope: BackendArrivalB10Scope?) async throws -> Evidence.Credential {
      let read = {
        try self.lock.withLock {
          guard !self.evidenceFailure else { throw BackendAccountFailure("synthetic-sensitive-provider-output") }
          return try self.credentialLocked()
        }
      }
      if let scope { return try scope.withCurrentGrant(read) }
      return try read()
    }
    func arrivalProfile(_ requirement: SignIns.Requirement, scope: BackendArrivalB10Scope) async throws -> BackendAccountProfile? {
      try scope.withCurrentGrant {
        try lock.withLock {
          lookups += 1
          guard !unavailable else { throw Evidence.Failure.profileUnavailable }
          return value.id == requirement.profileId && value.provider == requirement.provider ? value : nil
        }
      }
    }
    func withArrivalSignIn<T>(profile: BackendAccountProfile, credential: Evidence.Credential,
      operation: () throws -> T) throws -> T {
      try lock.withLock {
        guard value == profile, credential == (try credentialLocked()) else { throw Evidence.Failure.credentialChanged }
        return try operation()
      }
    }
    func find(_ id: String) async throws -> BackendAccountProfile? {
      try lock.withLock {
        lookups += 1
        guard !unavailable else { throw BackendAccountFailure("synthetic-sensitive-profile-output") }
        return id == value.id ? value : nil
      }
    }
    func managed(_ profile: BackendAccountProfile) async -> Bool { lock.withLock { owned && !profile.system } }
    func summaries() async throws -> [BackendAccountVaultSummary] { [] }
    func vaultUsable() async -> Bool { false }
    func loginPath() async throws -> String { root.path }
    func binary(_ provider: String, path: String, refresh: Bool) async -> BackendNativeProviders.Binary {
      .init(id: provider, onPath: root.appendingPathComponent("unused-provider").path,
        runnable: root.appendingPathComponent("unused-provider").path, version: "fixture", broken: false,
        said: nil, usedAlternate: false, checkedAt: Date(timeIntervalSince1970: 1))
    }
    func probeEnvironment(_ profile: BackendAccountProfile, provider: String, path: String) async throws -> [String: String] {
      var environment = configuration.inheritedEnvironment
      if let key = BackendAccountStrategies.strategy(provider)?.configEnv { environment[key] = profile.configDir }
      return environment
    }
    func recheck(_ profile: BackendAccountProfile) async throws {}
    func readJSON(_ file: URL) -> NativeRPCValue { .null }
    func nonEmptyFile(_ file: URL) -> Bool { false }
  }

  /// The old native/host dependency contract deliberately lacks provider proof.
  private struct Legacy: BackendAppAccountSignInDependencies {
    let scratch: Scratch
    var configuration: BackendAccountConfiguration { scratch.configuration }
    func find(_ id: String) async throws -> BackendAccountProfile? { try await scratch.find(id) }
    func managed(_ profile: BackendAccountProfile) async -> Bool { await scratch.managed(profile) }
    func summaries() async throws -> [BackendAccountVaultSummary] { [] }
    func vaultUsable() async -> Bool { false }
    func loginPath() async throws -> String { try await scratch.loginPath() }
    func binary(_ provider: String, path: String, refresh: Bool) async -> BackendNativeProviders.Binary {
      await scratch.binary(provider, path: path, refresh: refresh)
    }
    func probeEnvironment(_ profile: BackendAccountProfile, provider: String, path: String) async throws -> [String: String] {
      try await scratch.probeEnvironment(profile, provider: provider, path: path)
    }
    func recheck(_ profile: BackendAccountProfile) async throws {}
    func readJSON(_ file: URL) -> NativeRPCValue { .null }
    func nonEmptyFile(_ file: URL) -> Bool { false }
  }

  private struct Fixture: Sendable {
    let scratch: Scratch
    let commands = Commands()
    let calls = Calls()
    let launches = Launches()
    let rpc = NativeRPCContext(caller: .internalEngine, ownerID: "fixture-witness", capabilities: ["profiles"])
    init(provider: String = "codex", system: Bool = false) throws { scratch = try Scratch(provider: provider, system: system) }
    var requirement: SignIns.Requirement { .init(provider: scratch.profile.provider, profileId: scratch.profile.id) }
    func service(legacy: Bool = false) -> BackendAppAccountSignInService {
      let dependencies: any BackendAppAccountSignInDependencies = legacy ? Legacy(scratch: scratch) : scratch
      return .init(dependencies: dependencies, executor: commands, clock: BackendAppSessionSystemClock(),
        authorizeMetadata: { [calls] in try calls.read($0) }, authorizeMutation: { [calls] in try calls.mutate($0) },
        beginFlow: { [launches] _, profile, provider, _, arguments, environment, _ in
          launches.start(profile: profile, provider: provider, arguments: arguments, environment: environment)
        })
    }
    func actor(_ service: BackendAppAccountSignInService) throws -> SignIns {
      try SignIns(deviceId: "synthetic-device", ports: .init(inspect: { requirement in
        try await service.arrivalInspection(requirement, rpc: rpc)
      }, authorize: { _, _ in false }, openProviderSignIn: { _ in throw CloudFailure.unavailable }, changed: { _ in }))
    }
    func authority() -> BackendArrivalW4AI.Authority {
      .init(subject: "fixture-account", deviceId: UUID().uuidString.lowercased(), lifetime: CloudArrivalWriteLifetime(), check: {})
    }
    func scope(_ authority: BackendArrivalW4AI.Authority, provider: String? = nil,
      subject: String? = nil, rpc: NativeRPCContext? = nil) -> BackendArrivalB10Scope {
      .init(subject: subject ?? authority.subject, revision: "fixture-current-grant", rpc: rpc ?? self.rpc,
        projects: nil, folders: nil, providers: provider.map { [$0] })
    }
  }

  private struct GateAuth: CloudAuthenticationPort {
    let account: String
    let device: String
    func credentials() async throws -> CloudAuthSession {
      .init(accessToken: "synthetic-access", refreshToken: "synthetic-refresh", expiresAt: 10_000,
        user: .init(id: account, displayName: "Fixture"), capabilities: .init(features: []))
    }
    func deviceRegistration() async throws -> CloudDeviceRegistration {
      let key = CloudPublicJWK(kty: "EC", crv: "P-256", x: String(repeating: "A", count: 43), y: String(repeating: "A", count: 43))
      return .init(deviceId: device, label: "Fixture", platform: .macos, appVersion: "fixture", signPublicJwk: key, wrapPublicJwk: key)
    }
    func signRequest(method: String, pathAndQuery: String, body: Data,
      timestamp: Int64, requestId: String) async throws -> CloudRequestProof {
      .init(deviceId: device, time: timestamp, requestId: requestId, signature: String(repeating: "A", count: 86))
    }
  }

  private struct GateHTTP: ArrivalHTTPPort {
    let legacy: Bool
    let entitled: Bool
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      if legacy { return .init(status: 404, body: Data()) }
      let requestId = try XCTUnwrap(request.value(forHTTPHeaderField: "X-TD-Request"))
      let capabilities = ArrivalCapabilities(requestId: requestId, protocolName: CloudArrivalWire.protocolName,
        enabled: true, storageEntitled: entitled, formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat],
        maxPartBytes: try ArrivalCounter(Int64(CloudArrivalWire.maximumPartBytes)), maxParts: 10_000,
        transfersPerDevice: 8, transfersPerAccount: 32, openUploadsPerDevice: 16,
        controlBodyBytes: CloudArrivalWire.maximumControlBytes, storageLimitBytes: try ArrivalCounter(1_000_000),
        storedBytes: .zero, reservedBytes: .zero, unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
      return .init(status: 200, body: try CloudWire.canonical(capabilities))
    }
  }

  private func composition(_ fixture: Fixture, enabled: Bool, legacy: Bool = false,
    entitled: Bool = true, supplier: Bool = true) throws -> BackendArrivalComposition {
    let subject = CloudSubject(issuer: "https://issuer.arrival.test", sub: UUID().uuidString.lowercased())
    let endpoint = try CloudSyncEndpoint(base: XCTUnwrap(URL(string: "https://service.arrival.test/v1")),
      environment: .test, objectHosts: ["objects.arrival.test"])
    let transport = try CloudArrivalTransport(endpoint: endpoint, subject: subject,
      auth: GateAuth(account: subject.sub, device: UUID().uuidString.lowercased()),
      http: GateHTTP(legacy: legacy, entitled: entitled), switches: .init(arrivalV2: enabled), clock: { 1 })
    let make: BackendArrivalComposition.MakeEngine = { _, _ in
      // If admission accidentally activates, this NEW provider supplier leaves
      // observable scratch reads before reporting unavailable; it cannot pass
      // as an empty engine or open a real account.
      _ = try await fixture.service().arrivalInspection(fixture.requirement, rpc: fixture.rpc)
      throw CloudFailure.unavailable
    }
    return BackendArrivalComposition(transport: transport, current: { true }, makeEngine: supplier ? make : nil)
  }

  private func refused<T>(_ work: () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await work(); XCTFail("Expected a refusal", file: file, line: line) }
    catch { XCTAssertFalse(String(describing: error).contains("synthetic-sensitive"), file: file, line: line) }
  }

  private func refused<T>(_ expected: Evidence.Failure, _ work: () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await work(); XCTFail("Expected the owner refusal", file: file, line: line) }
    catch { XCTAssertEqual(error as? Evidence.Failure, expected, file: file, line: line) }
  }

  private func settings(_ fixture: Fixture, id: String = "settings", provider: String? = nil) async throws -> ArrivalEntry {
    let bytes = Data("{\"quiet\":true}".utf8)
    let profile = fixture.scratch.profile
    let path = try PortablePath(anchor: .home, segments: ["settings.json"])
    let source = BackendArrivalAISettings.Source(id: id, provider: provider ?? profile.provider,
      profileId: profile.id, file: path, format: .json)
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home),
      localPath: fixture.scratch.configuration.homeDirectory.path)])
    let capture = try await BackendArrivalAISettings.capture(previous: [], by: "fixture-original-author", at: 1,
      ports: .init(inventory: { .init(sources: [source], complete: true) }, read: { _ in bytes },
        disposition: { _ in .active }, lock: { _ in "synthetic-sealed-original" },
        asset: { _ in throw CloudFailure.unavailable }, paths: paths))
    let record = try XCTUnwrap(capture.records.first)
    let encoded = try CloudWire.canonical(record)
    return entry(kind: "ai-settings", id: record.recordId,
      payload: try CloudWire.decode(CloudValue.self, from: encoded))
  }

  private func entry(kind: String = "keys", id: String = "record", payload: CloudValue = .init(.null),
    version: String = UUID().uuidString.lowercased(), removed: ArrivalRemoval? = nil) -> ArrivalEntry {
    .init(kind: kind, recordId: id, projectId: nil, rootId: nil, versionId: version, parents: [],
      originDeviceId: UUID().uuidString.lowercased(), modifiedAt: 1, storageClass: .brain, keyEpoch: 1, platforms: [.macos],
      payloadType: "fixture-provider-selection", payload: payload, rawBytes: .zero,
      rawSha256: String(repeating: "a", count: 64), slices: [], removed: removed)
  }

  func testProviderReceiptAloneCanCreateTheNeedsSignInRow() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let actor = try f.actor(f.service())
    try await actor.begin(generation: "selected", requirements: [f.requirement])
    let status = try await actor.refresh(f.requirement)
    let snapshot = await actor.status()
    XCTAssertEqual(status.waiting, .providerSignIn)
    XCTAssertEqual(snapshot.rows.map(\.profileId), [f.requirement.profileId])
    XCTAssertEqual(f.launches.count, 0)
  }

  func testSignedOutWithoutProviderCapabilityIsNotACredentialException() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let actor = try f.actor(f.service(legacy: true))
    try await actor.begin(generation: "selected", requirements: [f.requirement])
    let status = try await actor.refresh(f.requirement)
    let snapshot = await actor.status()
    XCTAssertEqual(status.waiting, .unavailable)
    XCTAssertTrue(snapshot.rows.isEmpty)
    XCTAssertFalse(snapshot.ready)
  }

  func testUnknownStatusDoesNotPromoteEvenABoundReceipt() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    f.commands.answer(.init(stdout: "unrecognized vendor answer", exitCode: 1))
    let inspection = try await f.service().arrivalInspection(f.requirement, rpc: f.rpc)
    XCTAssertEqual(inspection, .unavailable)
  }

  func testSignedOutStaticCredentialWaitsForItsExistingKeyOwner() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    try f.scratch.writeReceipt(kind: .portable)
    let actor = try f.actor(f.service())
    try await actor.begin(generation: "selected", requirements: [f.requirement])
    let status = try await actor.refresh(f.requirement)
    let snapshot = await actor.status()
    XCTAssertEqual(status.waiting, .safeCredentials)
    XCTAssertTrue(snapshot.rows.isEmpty)
  }

  func testUnknownStaticCredentialNeverCreatesASignInButton() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    try f.scratch.writeReceipt(kind: .portable)
    f.commands.answer(.init(killed: true))
    let inspection = try await f.service().arrivalInspection(f.requirement, rpc: f.rpc)
    XCTAssertEqual(inspection, .safeCredentialsWaiting)
  }

  func testSignedInProviderDoesNotNeedAMachineBindingException() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    f.commands.answer(.init(stdout: "Logged in using ChatGPT", exitCode: 0))
    let inspection = try await f.service(legacy: true).arrivalInspection(f.requirement, rpc: f.rpc)
    XCTAssertEqual(inspection, .signedIn)
  }

  func testFailedEvidenceHasNoRawProviderOutput() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    f.scratch.failEvidence()
    let inspection = try await f.service().arrivalInspection(f.requirement, rpc: f.rpc)
    XCTAssertEqual(inspection, .unavailable)
  }

  func testWrongProviderReceiptCannotAuthorizeTheSelectedProfile() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    try f.scratch.writeReceipt(kind: .machineBoundRotating, provider: "claude")
    await refused(.credentialChanged) { try await f.service().arrivalInspection(f.requirement, rpc: f.rpc) }
  }

  func testWrongProfileReceiptCannotAuthorizeTheSelectedProvider() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    try f.scratch.writeReceipt(kind: .machineBoundRotating, profile: "another-profile")
    await refused(.credentialChanged) { try await f.service().arrivalInspection(f.requirement, rpc: f.rpc) }
  }

  func testMissingOriginalReceiptIsUnavailableRatherThanClockAuthored() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    try f.scratch.writeReceipt(kind: .machineBoundRotating, revision: "")
    await refused(.credentialChanged) { try await f.service().arrivalInspection(f.requirement, rpc: f.rpc) }
    XCTAssertEqual(f.launches.count, 0)
  }

  func testProfileChangedDuringProviderProbeIsRejected() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let gate = Gate()
    f.commands.pause { await gate.pause() }
    let service = f.service()
    let read = Task { try await service.arrivalInspection(f.requirement, rpc: f.rpc) }
    await gate.wait()
    f.scratch.changeProfile()
    await gate.release()
    await refused(.credentialChanged) { try await read.value }
  }

  func testRequirementsDecodeActualSettingsAndDeduplicateProfiles() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let first = try await settings(f)
    let second = try await settings(f, id: "other-settings")
    let requirements = try await Evidence.requirements(owner: f.service(), entries: [first, second], rpc: f.rpc)
    XCTAssertEqual(requirements, [f.requirement])
    XCTAssertEqual(f.commands.count, 0)
  }

  func testTrueZeroInventoryDoesNotTouchAProviderOrProfile() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let result = try await Evidence.requirements(owner: f.service(), entries: [], rpc: f.rpc)
    XCTAssertTrue(result.isEmpty)
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.commands.count, 0)
  }

  func testFailedProfileInventoryCannotBecomeTrueZero() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let original = try await settings(f)
    f.scratch.failLookup()
    await refused(.profileUnavailable) { try await Evidence.requirements(owner: f.service(), entries: [original], rpc: f.rpc) }
    XCTAssertEqual(f.commands.count, 0)
  }

  func testMalformedSelectedSettingsFailBeforeOwnerReads() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    await refused(.invalidEntry) { try await Evidence.requirements(owner: f.service(), entries: [entry(kind: "ai-settings")], rpc: f.rpc) }
    XCTAssertEqual(f.scratch.reads, 0)
  }

  func testConflictingOriginalsAreNotCollapsedIntoOneSuccessfulRequirement() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let original = try await settings(f)
    let conflict = entry(kind: original.kind, id: original.recordId, payload: original.payload)
    await refused(.invalidEntry) { try await Evidence.requirements(owner: f.service(), entries: [original, conflict], rpc: f.rpc) }
    XCTAssertEqual(f.scratch.reads, 0)
  }

  func testRemovedPayloadIsRefusedBeforeAnyBinOrProfileRead() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let removed = entry(kind: "ai-settings", removed: .init(intentId: UUID().uuidString.lowercased(), by: "ai", at: 1))
    await refused(.invalidEntry) { try await Evidence.requirements(owner: f.service(), entries: [removed], rpc: f.rpc) }
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.commands.count, 0)
  }

  func testProgramAndSafeCredentialRowsDoNotSelectALogin() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let rows = [entry(kind: "ai-programs", id: "codex"), entry(kind: "keys", id: "api"),
      entry(kind: "keys", id: "mcp"), entry(kind: "keys", id: "github"), entry(kind: "servers", id: "server")]
    let result = try await Evidence.requirements(owner: f.service(), entries: rows, rpc: f.rpc)
    XCTAssertTrue(result.isEmpty)
    XCTAssertEqual(f.scratch.reads, 0)
  }

  func testActualOwnerCompletionHintRefreshesTheSignInActor() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let service = f.service()
    let actor = try f.actor(service)
    try await actor.begin(generation: "selected", requirements: [f.requirement])
    _ = try await actor.refresh(f.requirement)
    let observation = try await Evidence.observation(owner: service, lifetime: CloudArrivalWriteLifetime())
    var events = observation.events.makeAsyncIterator()
    f.commands.answer(.init(stdout: "Logged in using ChatGPT", exitCode: 0))
    _ = try await service.invoke("profiles:signin", args: [.string(f.requirement.profileId),
      .object([.init("refresh", .bool(true))])], context: f.rpc)
    guard case .providerChanged? = await events.next() else { XCTFail("Missing provider completion event"); return }
    _ = try await actor.refresh(f.requirement)
    let after = await actor.status()
    XCTAssertTrue(after.ready)
    XCTAssertTrue(after.rows.isEmpty)
    await observation.cancel()
  }

  @MainActor func testW4CompletionProjectionIsTheExistingW7SignInSupplier() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let service = f.service()
    let actor = try f.actor(service)
    try await actor.begin(generation: "selected", requirements: [f.requirement])
    _ = try await actor.refresh(f.requirement)
    let presentation = NativeArrivalW4AIPresentation(report: { _ in })
    presentation.attach()
    defer { presentation.detach() }
    let lifetime = CloudArrivalWriteLifetime()
    func project(_ signIns: SignIns.Snapshot) {
      presentation.update(.init(generation: "selected", settings: .init(generation: "selected", ready: true,
        verified: 0, waiting: [:]), programs: .init(generation: "selected", inventoryKnown: true, programs: []),
        signIns: signIns, rows: []), lifetime: lifetime)
    }
    project(await actor.status())
    XCTAssertEqual(NativeArrivalWavePresentation.shared.signIns().map(\.provider), ["codex"])
    f.commands.answer(.init(stdout: "Logged in using ChatGPT", exitCode: 0))
    _ = try await actor.refresh(f.requirement)
    project(await actor.status())
    XCTAssertTrue(NativeArrivalWavePresentation.shared.signIns().isEmpty)
  }

  func testDetachDiscardsAlreadyQueuedEventsAndIsIdempotent() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let service = f.service()
    let observation = try await Evidence.observation(owner: service, lifetime: CloudArrivalWriteLifetime())
    _ = try await service.arrivalInspection(f.requirement, rpc: f.rpc)
    await observation.cancel()
    await observation.cancel()
    var iterator = observation.events.makeAsyncIterator()
    let event = await iterator.next()
    XCTAssertNil(event)
    XCTAssertEqual(f.launches.count, 0)
  }

  func testDetachFinishesAConcurrentStreamConsumer() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let service = f.service()
    let observation = try await Evidence.observation(owner: service, lifetime: CloudArrivalWriteLifetime())
    let consumer = Task { var iterator = observation.events.makeAsyncIterator(); return await iterator.next() }
    await observation.cancel()
    let event = await consumer.value
    XCTAssertNil(event)
  }

  func testOldDetachCannotCancelTheNewAttachmentSubscription() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let service = f.service()
    let old = try await Evidence.observation(owner: service, lifetime: CloudArrivalWriteLifetime())
    let fresh = try await Evidence.observation(owner: service, lifetime: CloudArrivalWriteLifetime())
    await old.cancel()
    _ = try await service.arrivalInspection(f.requirement, rpc: f.rpc)
    var iterator = fresh.events.makeAsyncIterator()
    guard case .providerChanged? = await iterator.next() else { XCTFail("The new subscription was detached"); return }
    await fresh.cancel()
  }

  func testAccountInvalidationDiscardsAnUnconsumedHint() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let service = f.service()
    let lifetime = CloudArrivalWriteLifetime()
    let observation = try await Evidence.observation(owner: service, lifetime: lifetime)
    _ = try await service.arrivalInspection(f.requirement, rpc: f.rpc)
    lifetime.invalidate()
    var iterator = observation.events.makeAsyncIterator()
    let event = await iterator.next()
    XCTAssertNil(event)
    await observation.cancel()
  }

  func testInactiveAccountCannotAcquireAProviderSubscription() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let lifetime = CloudArrivalWriteLifetime(); lifetime.invalidate()
    await refused { try await Evidence.observation(owner: f.service(), lifetime: lifetime) }
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.commands.count, 0)
  }

  func testProviderAdapterConstructionPerformsNoIO() throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    _ = f.service()
    _ = f.service(legacy: true)
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.commands.count, 0)
    XCTAssertEqual(f.launches.count, 0)
    XCTAssertTrue(f.calls.reads.isEmpty)
    XCTAssertTrue(f.calls.writes.isEmpty)
  }

  func testOffAdmissionDoesNotActivateTheProviderSupplier() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let composition = try composition(f, enabled: false)
    let state = try await composition.discover()
    XCTAssertEqual(state, .legacy)
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.commands.count, 0)
    await composition.stop()
  }

  func testLegacyServiceDoesNotActivateTheProviderSupplier() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let composition = try composition(f, enabled: true, legacy: true)
    let state = try await composition.discover()
    XCTAssertEqual(state, .legacy)
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.commands.count, 0)
    await composition.stop()
  }

  func testFreeAdmissionDoesNotActivateTheProviderSupplier() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let composition = try composition(f, enabled: true, entitled: false)
    let state = try await composition.discover()
    XCTAssertEqual(state, .legacy)
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.commands.count, 0)
    await composition.stop()
  }

  func testAbsentOwnerNeverBecomesAnEmptyCompleteProviderGraph() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let composition = try composition(f, enabled: true, supplier: false)
    let state = try await composition.discover()
    guard case .available = state else { XCTFail("The synthetic service did not advertise its capability"); return }
    let engine = await composition.engine
    XCTAssertNil(engine)
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.commands.count, 0)
    await composition.stop()
  }

  func testOriginalRPCAuthorizationIsPreservedByTheSignInOwner() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    _ = try await f.service().invoke("profiles:signin-start", args: [.string(f.requirement.profileId)], context: f.rpc)
    XCTAssertEqual(f.launches.count, 1)
    XCTAssertEqual(f.launches.lastArguments, ["login"])
    let observed = try XCTUnwrap(f.calls.writes.first)
    XCTAssertNoThrow(try Evidence.sameRPC(observed, f.rpc))
    XCTAssertEqual(f.launches.lastEnvironment["CODEX_HOME"], f.scratch.profile.configDir)
  }

  func testOwnLoginStillRequiresTheExistingExplicitConfirmation() async throws {
    let f = try Fixture(system: true); defer { try? f.scratch.remove() }
    let service = f.service()
    await refused { try await service.invoke("profiles:signin-start", args: [.string(f.requirement.profileId)], context: f.rpc) }
    XCTAssertEqual(f.launches.count, 0)
    let authorized = try await service.arrivalAuthorize(f.requirement, rpc: f.rpc)
    XCTAssertFalse(authorized)
    _ = try await service.invoke("profiles:signin-start", args: [.string(f.requirement.profileId),
      .object([.init("ownLogin", .bool(true))])], context: f.rpc)
    XCTAssertEqual(f.launches.count, 1)
    XCTAssertFalse(f.launches.lastEnvironment.keys.contains("OPENAI_API_KEY"))
    XCTAssertFalse(f.launches.lastEnvironment.keys.contains("ANTHROPIC_API_KEY"))
  }

  func testGeminiActionRemainsUnsupportedAndNeverStartsASession() async throws {
    let f = try Fixture(provider: "gemini"); defer { try? f.scratch.remove() }
    let service = f.service()
    let authorized = try await service.arrivalAuthorize(f.requirement, rpc: f.rpc)
    XCTAssertFalse(authorized)
    await refused { try await service.invoke("profiles:signin-start", args: [.string(f.requirement.profileId)], context: f.rpc) }
    XCTAssertEqual(f.launches.count, 0)
    XCTAssertEqual(f.commands.count, 0)
  }

  func testAnExternalProfileFolderDoesNotBecomeAppManaged() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    f.scratch.setOwned(false)
    let service = f.service()
    let authorized = try await service.arrivalAuthorize(f.requirement, rpc: f.rpc)
    XCTAssertFalse(authorized)
    await refused { try await service.invoke("profiles:signin-start", args: [.string(f.requirement.profileId)], context: f.rpc) }
    XCTAssertEqual(f.launches.count, 0)
  }

  func testWrongAccountIsRefusedBeforeAProviderRead() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let authority = f.authority()
    let denied = f.scope(authority, subject: "foreign-account")
    let ports = Evidence.ports(owner: f.service(), authority: authority, readScope: denied,
      callerScope: { _ in denied }, changed: { _ in })
    await refused { try await ports.inspect(f.requirement) }
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.commands.count, 0)
  }

  func testWrongProviderGrantIsRefusedBeforeAProfileRead() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let authority = f.authority()
    let denied = f.scope(authority, provider: "claude")
    let ports = Evidence.ports(owner: f.service(), authority: authority, readScope: denied,
      callerScope: { _ in denied }, changed: { _ in })
    await refused { try await ports.inspect(f.requirement) }
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.commands.count, 0)
  }

  func testChangedRPCDoesNotBorrowAResolvedCallerScope() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let authority = f.authority()
    let changed = NativeRPCContext(caller: f.rpc.caller, ownerID: f.rpc.ownerID, capabilities: f.rpc.capabilities)
    let scope = f.scope(authority)
    let ports = Evidence.ports(owner: f.service(), authority: authority, readScope: scope,
      callerScope: { _ in scope }, changed: { _ in })
    await refused { try await ports.inspectWithContext?(f.requirement, changed) }
    XCTAssertEqual(f.scratch.reads, 0)
  }

  func testMissingOriginalRPCDoesNotTurnAnUnattendedCallIntoApproval() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let authority = f.authority()
    let scope = f.scope(authority)
    let ports = Evidence.ports(owner: f.service(), authority: authority, readScope: scope,
      callerScope: { _ in scope }, changed: { _ in })
    let authorized = try await ports.authorize(f.requirement, nil)
    XCTAssertFalse(authorized)
    await refused { try await ports.openProviderSignIn(f.requirement) }
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.launches.count, 0)
  }

  func testAccountCancellationIsCheckedAtTheSynchronousFinalLaunch() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let authority = f.authority()
    let credential = try await f.scratch.arrivalCredential(profile: f.scratch.profile, rpc: f.rpc, scope: nil)
    let action = Evidence.Action(authority: authority, scope: f.scope(authority), rpc: f.rpc,
      profile: f.scratch.profile, credential: credential, owner: f.scratch)
    authority.lifetime.invalidate()
    XCTAssertThrowsError(try action.commit(profile: f.scratch.profile, rpc: f.rpc,
      authorize: { _ in }, operation: { XCTFail("Cancelled launch reached the process owner") })) { error in
      XCTAssertTrue(error is CancellationError)
    }
  }

  func testAttachmentCancellationIsCheckedAtTheSynchronousFinalLaunch() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    let authority = f.authority()
    let credential = try await f.scratch.arrivalCredential(profile: f.scratch.profile, rpc: f.rpc, scope: nil)
    let action = Evidence.Action(authority: authority, scope: f.scope(authority), rpc: f.rpc,
      profile: f.scratch.profile, credential: credential, owner: f.scratch)
    authority.stop()
    XCTAssertThrowsError(try action.commit(profile: f.scratch.profile, rpc: f.rpc,
      authorize: { _ in }, operation: { XCTFail("Detached launch reached the process owner") })) { error in
      XCTAssertTrue(error is CancellationError)
    }
    XCTAssertTrue(authority.lifetime.isActive)
  }

  func testRevokedOriginalRPCIsNotReplacedWithNativeAuthority() async throws {
    let f = try Fixture(); defer { try? f.scratch.remove() }
    f.calls.deny()
    await refused { try await f.service().arrivalInspection(f.requirement, rpc: f.rpc) }
    XCTAssertEqual(f.scratch.reads, 0)
    XCTAssertEqual(f.commands.count, 0)
  }
}
