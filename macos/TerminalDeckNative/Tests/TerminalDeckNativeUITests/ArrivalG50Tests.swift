import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

final class ArrivalG50Tests: XCTestCase, @unchecked Sendable {
  private typealias AI = BackendArrivalW4AI
  private typealias Settings = BackendArrivalAISettings
  private enum Refusal: Error, Equatable { case target, original, receipt, choice, mark, session }

  private final class Count: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var value: Int { lock.withLock { stored } }
    func add() { lock.withLock { stored += 1 } }
  }

  private actor Suspension {
    private var entered = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var release: CheckedContinuation<Void, Never>?
    func hold() async {
      entered = true
      for waiter in waiting { waiter.resume() }
      waiting = []
      await withCheckedContinuation { release = $0 }
    }
    func waitUntilEntered() async {
      if entered { return }
      await withCheckedContinuation { waiting.append($0) }
    }
    func resume() { release?.resume(); release = nil }
  }

  private struct Fixture: Sendable {
    let root: URL
    let configuration: BackendAccountConfiguration
    let endpoint: BackendSessionHookEndpoint
    let profiles: BackendAccountProfileStore
    let state: NativeStateStore
    let paths: BackendArrivalPaths
    let hooks: BackendSessionHookInstallation
    let account = CloudArrivalWriteLifetime()
    let attachment = CloudArrivalWriteLifetime()
    let authority: AI.Authority
    let rpc = NativeRPCContext(caller: .nativeApp, ownerID: "g50-synthetic-owner")

    init() throws {
      root = Bundle(for: ArrivalG50Tests.self).bundleURL.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent("ArrivalG50-" + UUID().uuidString,
        isDirectory: true).resolvingSymlinksInPath()
      let home = root.appendingPathComponent("home", isDirectory: true)
      let data = root.appendingPathComponent("Riley's 空 app", isDirectory: true)
      let project = root.appendingPathComponent("project", isDirectory: true)
      for folder in [home, data, project] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      }
      configuration = try .init(dataDirectory: data, homeDirectory: home, appName: "Arrival G50 Fixture",
        appID: "g50fixture", helperExecutable: root.appendingPathComponent("never-executed"), inheritedEnvironment: [:])
      let rows: [NativeRPCValue] = ["claude", "codex", "gemini"].map { provider in
        let id = Self.profileID(provider)
        let folder = provider == "gemini" ? "account-logins/" + id : "profiles/" + id
        return .object([.init("id", .string(id)), .init("name", .string(provider + " inactive")),
          .init("provider", .string(provider)), .init("configDir", .string(data.appendingPathComponent(folder).path)),
          .init("system", .bool(false)), .init("createdAt", .number(1000))])
      }
      try NativeRPCValue.object([.init("version", .number(1)), .init("profiles", .array(rows))])
        .encodedJSON().write(to: data.appendingPathComponent("profiles.json"))
      state = try .init(file: data.appendingPathComponent("state.json"), ownership: .exclusive, clock: { 1000 })
      profiles = try .init(configuration: configuration, stateStore: state)
      endpoint = .init(socketPath: data.appendingPathComponent("hook/hook.sock").path,
        configPath: data.appendingPathComponent("hook/hook-endpoint.conf").path,
        sessionEnvironment: "G50_SESSION", appID: "g50fixture")
      hooks = try .init(configuration: configuration, endpoint: endpoint,
        providerSettingsFiles: Dictionary(uniqueKeysWithValues: ["claude", "codex", "gemini"].map { provider in
          (provider, home.appendingPathComponent("." + provider + (provider == "codex" ? "/hooks.json" : "/settings.json")))
        }), offerFile: data.appendingPathComponent("offer.json"), authorizeMutation: { _ in }, arrivalProfiles: profiles)
      paths = try .init(anchors: [
        .init(identity: PortablePath(anchor: .home), localPath: home.path),
        .init(identity: PortablePath(anchor: .deck), localPath: data.path),
        .init(identity: PortablePath(anchor: .project, projectId: "registered", rootId: "root"), localPath: project.path)
      ])
      authority = .init(subject: "synthetic-account", deviceId: UUID().uuidString, lifetime: account, check: {})
    }

    private static func profileID(_ provider: String) -> String {
      provider == "gemini" ? "api-key-" + String(repeating: "a", count: 24) : provider + "-sleeping"
    }
    func file(_ provider: String, inactive: Bool = false) -> URL {
      let folder = provider == "gemini" ? configuration.accountLoginsRoot : configuration.profilesRoot
      let parent = inactive ? folder.appendingPathComponent(Self.profileID(provider))
        : configuration.homeDirectory.appendingPathComponent("." + provider)
      return parent.appendingPathComponent(provider == "codex" ? "hooks.json" : "settings.json")
    }
    func source(_ provider: String, inactive: Bool = false, at target: URL? = nil, scope: Settings.Scope? = nil) throws -> Settings.Source {
      let target = target ?? file(provider, inactive: inactive)
      return .init(id: "fixture/" + provider + (inactive ? "/inactive" : "/default"), provider: provider,
        profileId: inactive ? Self.profileID(provider) : BackendAccountProfile.systemID(provider),
        scope: scope ?? (inactive ? .profile : .home), file: try paths.export(target.path), format: .json)
    }
    func write(_ bytes: Data, to target: URL) throws {
      try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try bytes.write(to: target)
    }
    func write(_ value: NativeRPCValue, to target: URL) throws {
      try write(value.encodedJSON(pretty: true) + Data("\n".utf8), to: target)
    }
    func read(_ target: URL) throws -> NativeRPCValue {
      let bytes = try Data(contentsOf: target)
      return try .parseJSON(bytes, maximumBytes: bytes.count)
    }
    func cleanup() async throws {
      await profiles.close()
      await state.close()
      try FileManager.default.removeItem(at: root)
    }

    /// A scratch file-owner port: actual writer lease and original CAS, then the
    /// already-held-account callback used by the production file owner. Rejections
    /// model that owner's receipt/mark/choice/session decisions, not replacements.
    func mutation(at target: URL, before: @escaping @Sendable () throws -> Void = {},
      after: @escaping @Sendable () throws -> Void = {}) -> Settings.FileMutation {
      let authority = authority, account = account
      return { destination, expected, commit in
        guard destination == target else { throw Refusal.target }
        let lease = try BackendAccountWriterLease(file: destination)
        try withExtendedLifetime(lease) {
          guard try BackendAccountFiles.boundedRead(destination, maximum: Int.max) == expected else { throw Refusal.original }
          try before()
          try account.withMutation {
            try authority.withAttachmentMutation(under: account) { try commit() }
          }
          try after()
        }
      }
    }
  }

  private func withFixture(_ work: (Fixture) async throws -> Void) async throws {
    let fixture = try Fixture()
    do { try await work(fixture); try await fixture.cleanup() }
    catch { try await fixture.cleanup(); throw error }
  }
  private func failure<T>(_ work: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async -> Error? {
    do { _ = try await work(); XCTFail("Expected an owner refusal", file: file, line: line); return nil }
    catch { return error }
  }
  private static func imported(event: String = "SessionStart", prose: String = "Keep /Users/source/my words unchanged") -> NativeRPCValue {
    let own = NativeRPCValue.object([.init("type", .string("command")),
      .init("command", .string("/usr/bin/curl -K '/source/hook-endpoint.conf' # g50fixture-hook")),
      .init("description", .string("An imported description")), .init("timeout", .number(17))])
    let foreign = NativeRPCValue.object([.init("type", .string("command")), .init("command", .string("echo foreign # another-hook"))])
    let group = NativeRPCValue.object([.init("matcher", .string("Bash|Read")),
      .init("sequential", .bool(true)), .init("hooks", .array([foreign, own]))])
    let hooks = NativeRPCValue.object([.init(event, .array([group]))])
    return .object([.init("prose", .string(prose)), .init("permissions", .object([.init("mode", .string("ask"))])),
      .init("hooks", hooks)])
  }
  private static func command(in value: NativeRPCValue, event: String = "SessionStart") -> String? {
    value["hooks"][event].elements?.first?["hooks"].elements?.last?["command"].string
  }

  /// Every unused provider/native/service port refuses. This is a test-only
  /// attachment around the real W4 runtime, not a production owner supplier.
  private func runtime(_ f: Fixture,
    observe: @escaping @Sendable () async throws -> AI.Observation,
    cancelBytes: @escaping @Sendable () async -> Void,
    manualReads: Count = Count()) throws -> AI.Runtime {
    let unavailable = Refusal.target
    let paths = f.paths
    let capture = Settings.CapturePorts(inventory: { throw unavailable }, read: { _ in throw unavailable },
      disposition: { _ in throw unavailable }, lock: { _ in throw unavailable }, asset: { _ in throw unavailable }, paths: paths)
    let place = Settings.PlacePorts(paths: paths, current: { _ in throw unavailable }, unlock: { _ in throw unavailable },
      instanceHook: { try await f.hooks.arrivalInstanceHook($0) }, commit: { _ in throw unavailable },
      readBack: { _ in throw unavailable }, asset: { _ in throw unavailable }, readAsset: { _ in throw unavailable })
    let installer = BackendCloudToolsInstallers.Arrival(disposition: { _ in throw unavailable },
      resolveOfficial: { _, _ in throw unavailable }, observe: { _ in throw unavailable }, authorize: { _, _ in throw unavailable },
      osConsent: { _ in throw unavailable }, stageVerified: { _ in throw unavailable }, codingAI: { _, _ in throw unavailable },
      helper: { _, _ in throw unavailable }, changed: { _ in })
    let auth = BackendArrivalProgramSignIns.Ports(inspect: { _ in throw unavailable }, authorize: { _, _ in throw unavailable },
      openProviderSignIn: { _ in throw unavailable }, changed: { _ in })
    let chatCapture = BackendArrivalChats.CapturePorts(paths: paths, inventory: { throw unavailable },
      disposition: { _ in throw unavailable }, open: { _ in throw unavailable }, store: { _, _, _, _, _, _ in throw unavailable })
    let chatPlace = BackendArrivalChats.PlacePorts(paths: paths, disposition: { _ in throw unavailable },
      target: { _ in throw unavailable }, raw: { _ in throw unavailable }, retain: { _ in throw unavailable },
      commit: { _ in throw unavailable }, readBack: { _ in throw unavailable })
    let appCapture = BackendArrivalAppChats.CapturePorts(paths: paths, sourceIds: [], inventory: { throw unavailable },
      disposition: { _ in throw unavailable }, store: { _, _, _, _, _, _ in throw unavailable })
    let appPlace = BackendArrivalAppChats.PlacePorts(paths: paths, disposition: { _ in throw unavailable },
      raw: { _ in throw unavailable }, retain: { _ in throw unavailable }, target: { _ in throw unavailable },
      commit: { _ in throw unavailable }, readBack: { _ in throw unavailable })
    let entries = AI.Entries(current: { throw unavailable }, settingsEntry: { _ in throw unavailable },
      settingsRecord: { _ in throw unavailable }, programInventory: { throw unavailable }, programManifest: { _ in throw unavailable })
    let bytes = AI.Bytes(read: { _, _, _ in throw unavailable }, stage: { _ in throw unavailable },
      write: { _, _, _ in throw unavailable }, verify: { _ in throw unavailable }, abandon: { _ in throw unavailable }, cancel: cancelBytes)
    let whatsApp = BackendArrivalAppChats.WhatsAppPorts(merge: { _, _ in throw unavailable },
      sessionArrived: { _, _, _ in throw unavailable }, readBack: { _ in throw unavailable })
    let manual = BackendArrivalComposition.ManualAccess(owners: { manualReads.add(); throw unavailable },
      contents: { manualReads.add(); throw unavailable }, open: { _, _ in manualReads.add(); throw unavailable },
      useVersion: { _, _ in manualReads.add(); throw unavailable })
    let owners = AI.Owners(settingsCapture: capture, settingsPlace: place, installer: installer, providerAuth: auth,
      chatsCapture: chatCapture, chatsPlace: chatPlace, appCapture: appCapture, appPlace: appPlace, entries: entries, bytes: bytes,
      disposition: { _ in throw unavailable }, signInRequirements: { _ in throw unavailable },
      localSessionRequirements: { throw unavailable }, sessionRows: { throw unavailable }, whatsApp: whatsApp,
      withSessionMove: { _, _ in throw unavailable }, observe: observe, lifecycle: { _ in throw unavailable }, manual: manual,
      toolScope: { _, _ in .init(subject: f.authority.subject, revision: "synthetic-current-grant", providers: ["claude"]) },
      report: { _ in })
    return try .init(authority: f.authority, platform: "macos-arm64", toolsRoot: f.root.appendingPathComponent("tools"),
      brainEpoch: 1, owners: owners, sourceChanged: { _ in }, changed: { _ in })
  }

  // Expanded cases: 1
  func testStopDrainsLateObservationAcquisitionAndOnlyItsStageOwner() async throws {
    try await withFixture { f in
      let suspended = Suspension(), observations = Count(), stages = Count()
      let cancellation = AsyncStream<Void>.makeStream(), events = AsyncStream<AI.Event>.makeStream()
      let ownStage = f.root.appendingPathComponent("owned-stage"), unrelated = f.root.appendingPathComponent("other-stage")
      try f.write(Data("own".utf8), to: ownStage)
      try f.write(Data("other".utf8), to: unrelated)
      let owner = try runtime(f, observe: {
        await withTaskCancellationHandler { await suspended.hold() } onCancel: {
          cancellation.continuation.yield(())
          cancellation.continuation.finish()
        }
        return .init(events: events.stream, cancel: { observations.add(); events.continuation.finish() })
      }, cancelBytes: {
        stages.add()
        do { try FileManager.default.removeItem(at: ownStage) }
        catch { XCTFail("The owned synthetic stage was not drained") }
      })
      let start = Task { try await owner.start() }
      await suspended.waitUntilEntered()
      let done = Count()
      let stop = Task { await owner.stop(); done.add() }
      for await _ in cancellation.stream { break }
      XCTAssertEqual(done.value, 0)
      XCTAssertEqual(stages.value, 0)
      await suspended.resume()
      _ = await failure { try await start.value }
      await stop.value
      XCTAssertEqual(done.value, 1)
      XCTAssertEqual(observations.value, 1)
      XCTAssertEqual(stages.value, 1)
      XCTAssertFalse(FileManager.default.fileExists(atPath: ownStage.path))
      XCTAssertEqual(try Data(contentsOf: unrelated), Data("other".utf8))
      await owner.stop()
      XCTAssertEqual(stages.value, 1)
    }
  }

  // Expanded cases: 1
  func testConcurrentStopCallersJoinTheSameStageDrain() async throws {
    try await withFixture { f in
      let stage = Suspension(), observations = Count(), stages = Count(), done = Count()
      let events = AsyncStream<AI.Event>.makeStream()
      let owner = try runtime(f, observe: {
        .init(events: events.stream, cancel: { observations.add(); events.continuation.finish() })
      }, cancelBytes: { stages.add(); await stage.hold() })
      try await owner.start()
      let first = Task { await owner.stop(); done.add() }
      await stage.waitUntilEntered()
      let second = Task { await owner.stop(); done.add() }
      await Task.yield()
      XCTAssertEqual(done.value, 0)
      await stage.resume()
      await first.value
      await second.value
      XCTAssertEqual(done.value, 2)
      XCTAssertEqual(stages.value, 1)
      XCTAssertEqual(observations.value, 1)
    }
  }

  // Expanded cases: 1
  func testInertAttachmentAndExistingToolsCannotReachManualBinOwners() async throws {
    try await withFixture { f in
      let manualReads = Count(), observations = Count(), stages = Count()
      let owner = try runtime(f, observe: { observations.add(); throw Refusal.target },
        cancelBytes: { stages.add() }, manualReads: manualReads)
      let access = BackendDeckToolsAppAccess(caller: { _ in .init(kind: .session, sessionID: "synthetic-session") },
        knownFolder: { _, _ in throw Refusal.target }, session: { _, _ in throw Refusal.target },
        runnableProject: { _, _ in throw Refusal.target }, rpc: { _ in f.rpc },
        authorize: { _, _, _, _, _, _ in }, record: { _, _, _, _ in })
      let tools = try await owner.tools(access: access, perform: { _, _ in throw Refusal.target })
      XCTAssertEqual(Set(tools.map(\.id)), ["cloud.arrival.ai.status", "cloud.arrival.ai.sign_in"])
      let context = BackendMCPCallContext(sessionID: "synthetic-session", machineID: "synthetic-device", projectRoot: nil,
        attended: false, allowedTools: Set(tools.map(\.id)), allowedTiers: [.read, .act], cancellation: .init())
      let status = try XCTUnwrap(tools.first { $0.id == "cloud.arrival.ai.status" })
      _ = try await status.handler(context, .object([]))
      _ = await failure { try await status.handler(context, .object([.init("allowBin", .bool(true))])) }
      XCTAssertEqual(manualReads.value, 0)
      XCTAssertEqual(observations.value, 0)
      XCTAssertEqual(stages.value, 0)
      await owner.stop()
    }
  }

  // Expanded cases: 3
  func testDestinationEndpointUsesPortableShellQuoting() async throws {
    try await withFixture { f in
      for provider in ["claude", "codex", "gemini"] {
        let command = try await f.hooks.arrivalInstanceHook(provider + "/SessionStart")
        let start = try XCTUnwrap(command.range(of: "-K "))
        let end = try XCTUnwrap(command.range(of: " --data-binary", range: start.upperBound..<command.endIndex))
        let literal = String(command[start.upperBound..<end.lowerBound])
        XCTAssertEqual(try Settings.Fields.posixWords(literal), [f.endpoint.configPath])
        XCTAssertTrue(command.contains("http://localhost/hook/" + provider + "/SessionStart"))
        XCTAssertFalse(command.contains("/source/"))
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.endpoint.configPath))
    }
  }

  // Expanded cases: 4
  func testUnknownEndpointIdentitiesAreUnavailable() async throws {
    try await withFixture { f in
      for identity in ["codex/Unknown", "codex/SessionStart/extra", "/SessionStart", "unknown/Stop"] {
        let error = await failure { try await f.hooks.arrivalInstanceHook(identity) }
        XCTAssertEqual(error as? AI.Failure, .ownerBindingUnavailable)
      }
    }
  }

  // Expanded cases: 3
  func testInactiveProfileDeclarationsUseRetainedProfileAndPathOwners() async throws {
    try await withFixture { f in
      let declarations = try await f.hooks.arrivalDeclarations(profiles: f.profiles, paths: f.paths)
      for provider in ["claude", "codex", "gemini"] {
        let target = f.file(provider, inactive: true)
        try f.write(Self.imported(), to: target)
        let fields = try declarations(f.source(provider, inactive: true), target)
        XCTAssertEqual(fields, [.init(pointer: "/hooks/SessionStart/0/hooks/1/command", projection: .instanceHook(provider + "/SessionStart"))])
        XCTAssertEqual(try f.read(target)["prose"].string, "Keep /Users/source/my words unchanged")
      }
    }
  }

  // Expanded cases: 2
  func testProjectAndLocalSettingsEndpointsAreDeclaredWithoutCapturingProse() async throws {
    try await withFixture { f in
      let declarations = try await f.hooks.arrivalDeclarations(profiles: f.profiles, paths: f.paths)
      let local = f.file("claude", inactive: true).deletingLastPathComponent().appendingPathComponent("settings.local.json")
      let project = f.root.appendingPathComponent("project/.claude/settings.json")
      for target in [local, project] {
        try f.write(Self.imported(), to: target)
        let source = try f.source("claude", inactive: true, at: target, scope: target == project ? .project : .profile)
        let fields = try declarations(source, target)
        XCTAssertEqual(fields.count, 1)
        XCTAssertFalse(fields.contains { $0.pointer == "/prose" })
      }
    }
  }

  // Expanded cases: 1
  func testMismatchedPortableDestinationIsNotAnEmptyDeclarationInventory() async throws {
    try await withFixture { f in
      let declarations = try await f.hooks.arrivalDeclarations(profiles: f.profiles, paths: f.paths)
      let source = try f.source("claude", inactive: true)
      try f.write(Self.imported(), to: f.file("claude"))
      XCTAssertThrowsError(try declarations(source, f.file("claude")))
    }
  }

  // Expanded cases: 1
  func testUnknownProfileCannotBorrowAnotherProfilesHookFile() async throws {
    try await withFixture { f in
      let target = f.file("codex", inactive: true)
      try f.write(Self.imported(), to: target)
      let declarations = try await f.hooks.arrivalDeclarations(profiles: f.profiles, paths: f.paths)
      let source = try Settings.Source(id: "unknown", provider: "codex", profileId: "unknown", scope: .profile,
        file: f.paths.export(target.path), format: .json)
      XCTAssertThrowsError(try declarations(source, target))
    }
  }

  // Expanded cases: 2
  func testMissingInventoryRefusesWhileReadableZeroIsExplicit() async throws {
    try await withFixture { f in
      let target = f.file("claude", inactive: true)
      let declarations = try await f.hooks.arrivalDeclarations(profiles: f.profiles, paths: f.paths)
      let source = try f.source("claude", inactive: true)
      XCTAssertThrowsError(try declarations(source, target))
      try f.write(.object([.init("prose", .string("No hooks here"))]), to: target)
      XCTAssertEqual(try declarations(source, target), [])
    }
  }

  // Expanded cases: 4
  func testMalformedHookInventoryNeverMasqueradesAsZero() async throws {
    try await withFixture { f in
      let declarations = try await f.hooks.arrivalDeclarations(profiles: f.profiles, paths: f.paths)
      let target = f.file("claude"), source = try f.source("claude")
      let invalid: [NativeRPCValue] = [.array([]), .object([.init("hooks", .string("wrong"))]),
        .object([.init("hooks", .object([.init("SessionStart", .object([]))]))]),
        .object([.init("hooks", .object([.init("SessionStart", .array([.object([.init("matcher", .string(""))])]))]))])]
      for value in invalid {
        try f.write(value, to: target)
        XCTAssertThrowsError(try declarations(source, target))
      }
    }
  }

  // Expanded cases: 1
  func testUnknownOwnedEventCannotTravelAsOrdinarySourceEndpoint() async throws {
    try await withFixture { f in
      let target = f.file("codex")
      try f.write(Self.imported(event: "FutureEvent"), to: target)
      let declarations = await f.hooks.arrivalDeclarations()
      XCTAssertThrowsError(try declarations(f.source("codex"), target))
    }
  }

  // Expanded cases: 1
  func testSettingsProseHasNoNewEightMiBCutoff() async throws {
    try await withFixture { f in
      let target = f.file("gemini", inactive: true)
      try f.write(Self.imported(prose: String(repeating: "x", count: 9 * 1024 * 1024)), to: target)
      let declarations = try await f.hooks.arrivalDeclarations(profiles: f.profiles, paths: f.paths)
      XCTAssertEqual(try declarations(f.source("gemini", inactive: true), target).count, 1)
    }
  }

  // Expanded cases: 1
  func testConstructionAndDeclarationsDoNotInstallHooksOrConsent() async throws {
    try await withFixture { f in
      _ = try await f.hooks.arrivalDeclarations(profiles: f.profiles, paths: f.paths)
      for provider in ["claude", "codex", "gemini"] {
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file(provider).path))
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.configuration.dataDirectory.appendingPathComponent("offer.json").path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.endpoint.configPath))
    }
  }

  // Expanded cases: 1
  func testLegacyInstallKeepsItsExistingAuthorizationWithoutArrivalOwners() async throws {
    try await withFixture { f in
      let target = f.file("claude"), authorizations = Count()
      try f.write(.object([.init("prose", .string("ordinary install"))]), to: target)
      let hooks = try BackendSessionHookInstallation(configuration: f.configuration, endpoint: f.endpoint,
        providerSettingsFiles: Dictionary(uniqueKeysWithValues: ["claude", "codex", "gemini"].map { ($0, f.file($0)) }),
        offerFile: f.configuration.dataDirectory.appendingPathComponent("offer.json"), authorizeMutation: { rpc in
          guard rpc.requestID == f.rpc.requestID else { throw Refusal.target }
          authorizations.add()
        })
      let status = try await hooks.install("claude", context: f.rpc)
      XCTAssertEqual(status.state, "complete")
      XCTAssertEqual(authorizations.value, 1)
      XCTAssertEqual(try f.read(target)["prose"].string, "ordinary install")
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.configuration.dataDirectory.appendingPathComponent("offer.json").path))
    }
  }

  // Expanded cases: 1
  func testForeignProfileStoreCannotBecomeThisInstancesAuthority() async throws {
    try await withFixture { f in
      try await withFixture { other in
        let error = await failure { try await f.hooks.arrivalBindProfiles(other.profiles) }
        XCTAssertEqual(error as? AI.Failure, .ownerBindingUnavailable)
      }
    }
  }

  // Expanded cases: 1
  func testAbsentFileOwnerRefusesBeforeAProviderFileIsRead() async throws {
    try await withFixture { f in
      let error = await failure {
        try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: f.authority)
      }
      XCTAssertEqual(error as? AI.Failure, .ownerBindingUnavailable)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.file("claude").path))
    }
  }

  // Expanded cases: 2
  func testMismatchedAmbientAccountRefusesBeforeProfileOrFileAccess() async throws {
    try await withFixture { f in
      let checks = Count(), visits = Count()
      let authority = AI.Authority(subject: f.authority.subject, deviceId: UUID().uuidString, lifetime: f.account,
        check: { checks.add() })
      let wrongAccount = CloudArrivalWriteLifetime()
      let wrong = AI.Authority(subject: f.authority.subject, deviceId: UUID().uuidString, lifetime: wrongAccount, check: {})
      for keyScope in [false, true] {
        let error = await failure {
          try await Settings.$fileMutation.withValue(f.mutation(at: f.file("claude"), before: { visits.add() })) {
            if keyScope {
              try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: wrongAccount, attachment: .init())) {
                try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: authority)
              }
            } else {
              try await AI.$mutationAuthority.withValue(wrong) {
                try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: authority)
              }
            }
          }
        }
        XCTAssertEqual(error as? AI.Failure, .ownerBindingUnavailable)
      }
      XCTAssertEqual(checks.value, 0)
      XCTAssertEqual(visits.value, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.file("claude").path))
    }
  }

  // Expanded cases: 2
  func testCombinedFencesRejectDifferentAccountObjects() throws {
    for insideAccount in [false, true] {
      let account = CloudArrivalWriteLifetime()
      let authority = AI.Authority(subject: "same-subject", deviceId: "device", lifetime: account, check: {})
      let wrong = BackendArrivalW3Keys.MutationAuthority(account: CloudArrivalWriteLifetime(), attachment: .init())
      XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(wrong) {
        if insideAccount {
          return try account.withMutation { try authority.withAttachmentMutation(under: account) { 1 } }
        }
        return try authority.withMutation { 1 }
      })
    }
  }

  // Expanded cases: 2
  func testAccountCancellationReachesBothFinalEntryPaths() throws {
    for insideAccount in [false, true] {
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let authority = AI.Authority(subject: "account", deviceId: "device", lifetime: account, check: {})
      account.invalidate()
      XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
        if insideAccount {
          return try account.withMutation { try authority.withAttachmentMutation(under: account) { 1 } }
        }
        return try authority.withMutation { 1 }
      })
    }
  }

  // Expanded cases: 2
  func testSecretAttachmentCancellationReachesBothFinalEntryPaths() throws {
    for insideAccount in [false, true] {
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let authority = AI.Authority(subject: "account", deviceId: "device", lifetime: account, check: {})
      attachment.invalidate()
      XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
        if insideAccount {
          return try account.withMutation { try authority.withAttachmentMutation(under: account) { 1 } }
        }
        return try authority.withMutation { 1 }
      })
    }
  }

  // Expanded cases: 2
  func testAIStopFencesBothCombinedFinalEntryPaths() throws {
    for insideAccount in [false, true] {
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let authority = AI.Authority(subject: "account", deviceId: "device", lifetime: account, check: {})
      authority.stop()
      XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
        if insideAccount {
          return try account.withMutation { try authority.withAttachmentMutation(under: account) { 1 } }
        }
        return try authority.withMutation { 1 }
      })
    }
  }

  // Expanded cases: 2
  func testNestedW4CallDoesNotBypassNewSecretFence() throws {
    for insideAccount in [false, true] {
      let account = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
      let authority = AI.Authority(subject: "account", deviceId: "device", lifetime: account, check: {})
      attachment.invalidate()
      try authority.withMutation {
        XCTAssertThrowsError(try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
          if insideAccount { return try authority.withAttachmentMutation(under: account) { 1 } }
          return try authority.withMutation { 1 }
        })
      }
    }
  }

  // Expanded cases: 2
  func testAlreadyHeldAccountAllowsTransitiveCombinedOwnerWrites() throws {
    for sharedFence in [false, true] {
      let account = CloudArrivalWriteLifetime(), attachment = sharedFence ? account : CloudArrivalWriteLifetime()
      let authority = AI.Authority(subject: "account", deviceId: "device", lifetime: account, check: {})
      let written = try BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: account, attachment: attachment)) {
        try account.withMutation {
          try authority.withAttachmentMutation(under: account) {
            try AI.withCurrentOwnerMutation { try BackendArrivalW3Keys.withCurrentOwnerMutation { 37 } }
          }
        }
      }
      XCTAssertEqual(written, 37)
    }
  }

  #if !TD_HOST_ACCOUNT_BRIDGE
  // Expanded cases: 3
  func testLocalCommitRegeneratesOnlyThisInstanceCommandAndPreservesImportedProse() async throws {
    try await withFixture { f in
      for provider in ["claude", "codex", "gemini"] {
        let target = f.file(provider)
        let original = Self.imported()
        try f.write(original, to: target)
        let finished = Count()
        try await Settings.$fileMutation.withValue(f.mutation(at: target, after: { finished.add() })) {
          try await f.hooks.arrivalAlign(provider: provider, profileId: BackendAccountProfile.systemID(provider), authority: f.authority)
        }
        XCTAssertEqual(finished.value, 1)
        let result = try f.read(target)
        let generated = try await f.hooks.arrivalInstanceHook(provider + "/SessionStart")
        let expected = try Settings.Fields.setting(original, pointer: "/hooks/SessionStart/0/hooks/1/command", value: .string(generated))
        XCTAssertEqual(result, expected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.configuration.dataDirectory.appendingPathComponent("hook/backups").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.configuration.homeDirectory.appendingPathComponent(".codex/config.toml").path))
      }
    }
  }

  // Expanded cases: 1
  func testInactiveProfileAlignmentDoesNotTouchDefaultOrOtherProfiles() async throws {
    try await withFixture { f in
      let target = f.file("claude", inactive: true), untouched = f.file("claude")
      try f.write(Self.imported(), to: target)
      try f.write(Self.imported(prose: "default stays exact"), to: untouched)
      let before = try Data(contentsOf: untouched)
      try await Settings.$fileMutation.withValue(f.mutation(at: target)) {
        try await f.hooks.arrivalAlign(provider: "claude", profileId: "claude-sleeping", authority: f.authority)
      }
      XCTAssertEqual(try Data(contentsOf: untouched), before)
      let generated = try await f.hooks.arrivalInstanceHook("claude/SessionStart")
      XCTAssertEqual(Self.command(in: try f.read(target)), generated)
    }
  }

  // Expanded cases: 1
  func testRequiredFilesAlignsOnlyTheActualPendingLaunchProfile() async throws {
    try await withFixture { f in
      let target = f.file("claude", inactive: true)
      try f.write(Self.imported(), to: target)
      let needed = AI.SessionRequirements(programs: ["claude"], providers: [],
        settingsProviders: [.init(provider: "claude", profileId: "claude-sleeping")])
      try await BackendArrivalB5LaunchScope.$requirements.withValue(needed) {
        try await Settings.$fileMutation.withValue(f.mutation(at: target)) {
          try await f.authority.call { try await f.hooks.arrivalRequiredFiles(context: f.rpc) }
        }
      }
      let command = try await f.hooks.arrivalInstanceHook("claude/SessionStart")
      XCTAssertEqual(Self.command(in: try f.read(target)), command)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.file("codex").path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.file("gemini").path))
    }
  }

  // Expanded cases: 1
  func testExplicitEmptyLaunchSettingsDoNotOpenAnyProviderOwner() async throws {
    try await withFixture { f in
      try await BackendArrivalB5LaunchScope.$requirements.withValue(.init(programs: [], providers: [], settingsProviders: [])) {
        try await f.authority.call { try await f.hooks.arrivalRequiredFiles(context: f.rpc) }
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.file("claude").path))
    }
  }

  // Expanded cases: 1
  func testEmptyHooksAreNotInstalledByReceiveAlignment() async throws {
    try await withFixture { f in
      let target = f.file("codex")
      try f.write(.object([.init("prose", .string("no consent to install"))]), to: target)
      let before = try Data(contentsOf: target), commits = Count()
      try await Settings.$fileMutation.withValue(f.mutation(at: target, before: { commits.add() })) {
        try await f.hooks.arrivalAlign(provider: "codex", profileId: "system:codex", authority: f.authority)
      }
      XCTAssertEqual(commits.value, 0)
      XCTAssertEqual(try Data(contentsOf: target), before)
    }
  }

  // Expanded cases: 1
  func testReadableProfileWithoutSettingsDoesNotInstallAnything() async throws {
    try await withFixture { f in
      let target = f.file("claude"), commits = Count()
      try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try await Settings.$fileMutation.withValue(f.mutation(at: target, before: { commits.add() })) {
        try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: f.authority)
      }
      XCTAssertEqual(commits.value, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
  }

  // Expanded cases: 1
  func testFinalOwnerCASRefusesAConcurrentOriginalChange() async throws {
    try await withFixture { f in
      let target = f.file("claude"), edit = Data("{\"concurrent\":true}".utf8)
      try f.write(Self.imported(), to: target)
      let port: Settings.FileMutation = { destination, expected, work in
        XCTAssertEqual(destination, target)
        XCTAssertNotNil(expected)
        try edit.write(to: target)
        try f.mutation(at: target)(destination, expected, work)
      }
      let error = await failure {
        try await Settings.$fileMutation.withValue(port) {
          try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: f.authority)
        }
      }
      XCTAssertEqual(error as? Refusal, .original)
      XCTAssertEqual(try Data(contentsOf: target), edit)
    }
  }

  // Expanded cases: 4
  func testExactOwnerReceiptMarkChoiceAndSessionRefusalsArePropagated() async throws {
    try await withFixture { f in
      let target = f.file("gemini")
      for refusal in [Refusal.receipt, .mark, .choice, .session] {
        try f.write(Self.imported(), to: target)
        let before = try Data(contentsOf: target)
        let error = await failure {
          try await Settings.$fileMutation.withValue(f.mutation(at: target, before: { throw refusal })) {
            try await f.hooks.arrivalAlign(provider: "gemini", profileId: "system:gemini", authority: f.authority)
          }
        }
        XCTAssertEqual(error as? Refusal, refusal)
        XCTAssertEqual(try Data(contentsOf: target), before)
      }
    }
  }

  // Expanded cases: 1
  func testAccountRetirementInsideFinalCallbackPreventsWrite() async throws {
    try await withFixture { f in
      let target = f.file("claude")
      try f.write(Self.imported(), to: target)
      let before = try Data(contentsOf: target)
      _ = await failure {
        try await Settings.$fileMutation.withValue(f.mutation(at: target, before: { f.account.invalidate() })) {
          try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: f.authority)
        }
      }
      XCTAssertEqual(try Data(contentsOf: target), before)
    }
  }

  // Expanded cases: 1
  func testAttachmentStopInsideFinalCallbackPreventsWrite() async throws {
    try await withFixture { f in
      let target = f.file("claude")
      try f.write(Self.imported(), to: target)
      let before = try Data(contentsOf: target)
      _ = await failure {
        try await Settings.$fileMutation.withValue(f.mutation(at: target, before: { f.authority.stop() })) {
          try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: f.authority)
        }
      }
      XCTAssertEqual(try Data(contentsOf: target), before)
    }
  }

  // Expanded cases: 1
  func testSecretAttachmentRetirementInsideHookCommitPreventsWrite() async throws {
    try await withFixture { f in
      let target = f.file("claude")
      try f.write(Self.imported(), to: target)
      let before = try Data(contentsOf: target)
      _ = await failure {
        try await BackendArrivalW3Keys.$mutationAuthority.withValue(.init(account: f.account, attachment: f.attachment)) {
          try await Settings.$fileMutation.withValue(f.mutation(at: target, before: { f.attachment.invalidate() })) {
            try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: f.authority)
          }
        }
      }
      XCTAssertEqual(try Data(contentsOf: target), before)
    }
  }

  // Expanded cases: 1
  func testOnlyCommandTokenBytesChangeIncludingEscapedProseAndCRLF() async throws {
    try await withFixture { f in
      let target = f.file("claude")
      let originalCommand = "echo old # g50fixture-hook"
      let prefix = "{\r\n\t\"prose\":\"\\u0041 /source/words\",\r\n\t\"hooks\":{\"SessionStart\":[{\"hooks\":[{\"command\":"
      let suffix = ",\"description\":\"Keep \\u0062\"}]}]}}\r\n"
      let original = Data(prefix.utf8) + (try NativeRPCValue.string(originalCommand).encodedJSON()) + Data(suffix.utf8)
      try f.write(original, to: target)
      let generated = try await f.hooks.arrivalInstanceHook("claude/SessionStart")
      let expected = Data(prefix.utf8) + (try NativeRPCValue.string(generated).encodedJSON()) + Data(suffix.utf8)
      try await Settings.$fileMutation.withValue(f.mutation(at: target)) {
        try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: f.authority)
      }
      XCTAssertEqual(try Data(contentsOf: target), expected)
    }
  }

  // Expanded cases: 1
  func testMissingFileDoesNotTurnIntoAnInstalledHookFile() async throws {
    try await withFixture { f in
      let target = f.file("codex")
      let error = await failure {
        try await Settings.$fileMutation.withValue(f.mutation(at: target)) {
          try await f.hooks.arrivalAlign(provider: "codex", profileId: "system:codex", authority: f.authority)
        }
      }
      XCTAssertNotNil(error)
      XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
  }

  // Expanded cases: 1
  func testAlignmentPreservesPermissionsAndIndependentReadback() async throws {
    try await withFixture { f in
      let target = f.file("claude")
      try f.write(Self.imported(), to: target)
      try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path)
      try await Settings.$fileMutation.withValue(f.mutation(at: target)) {
        try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: f.authority)
      }
      let mode = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber
      XCTAssertEqual(mode?.intValue, 0o640)
      XCTAssertNotNil(Self.command(in: try f.read(target)))
    }
  }

  // Expanded cases: 1
  func testReceiveAlignmentDrainsBeforeReturningAndCannotWriteAfterRetirement() async throws {
    try await withFixture { f in
      let target = f.file("claude"), suspended = Suspension(), commits = Count()
      try f.write(Self.imported(), to: target)
      let before = try Data(contentsOf: target)
      let authority = AI.Authority(subject: "synthetic-account", deviceId: UUID().uuidString, lifetime: f.account,
        check: { await suspended.hold() })
      let task = Task {
        try await Settings.$fileMutation.withValue(f.mutation(at: target, after: { commits.add() })) {
          try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: authority)
        }
      }
      await suspended.waitUntilEntered()
      authority.stop()
      task.cancel()
      await suspended.resume()
      _ = await failure { try await task.value }
      XCTAssertEqual(commits.value, 0)
      XCTAssertEqual(try Data(contentsOf: target), before)
      // No delayed callback can outlive the awaited task; a replacement stays usable.
      try await Settings.$fileMutation.withValue(f.mutation(at: target)) {
        try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: f.authority)
      }
      XCTAssertNotEqual(try Data(contentsOf: target), before)
    }
  }
  #else
  // Expanded cases: 1
  func testShippedHostRefusesAbsentFinalAuthorityBeforeFileAccess() async throws {
    try await withFixture { f in
      let target = f.file("claude"), visits = Count()
      let error = await failure {
        try await Settings.$fileMutation.withValue(f.mutation(at: target, before: { visits.add() })) {
          try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: f.authority)
        }
      }
      XCTAssertEqual(error as? AI.Failure, .ownerBindingUnavailable)
      XCTAssertEqual(visits.value, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
  }

  // Expanded cases: 1
  func testHostedFinalGuardRejectsClosedActualAuthorityInsideFileCommit() async throws {
    try await withFixture { f in
      let target = f.file("claude"), visits = Count(), attachment = UUID()
      try f.write(Self.imported(), to: target)
      let before = try Data(contentsOf: target)
      let host = BackendHOSTAccountControlAuthority(hostInstance: UUID(), currentAttachment: { attachment },
        authorizeRPC: { _, _, _ in }, authorizeMetadata: { _ in }, authorizeMutation: { _ in })
      let request = try host.begin(channel: "hooks:sync", arguments: [], context: f.rpc)
      _ = try await host.authorize(request: request, cancellation: BackendMCPCancellation())
      let error = await failure {
        try await Settings.$fileMutation.withValue(f.mutation(at: target, before: { visits.add(); host.close() })) {
          try await f.hooks.arrivalAlign(provider: "claude", profileId: "system", authority: f.authority,
            hostAuthority: host, context: BackendHOSTAccountControlContext(f.rpc))
        }
      }
      XCTAssertNotNil(error)
      XCTAssertEqual(visits.value, 1)
      XCTAssertEqual(try Data(contentsOf: target), before)
    }
  }
  #endif
}
