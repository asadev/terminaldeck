import Foundation
import Testing
import TerminalDeckNativeCore
@testable import TerminalDeckBackend

/// Entirely injected, in-memory fixtures. No package, process, provider home or real settings touched.
@Suite("ArrivalProgramInstallTests")
struct ArrivalProgramInstallTests {
  typealias Programs = BackendArrivalPrograms
  typealias SignIns = BackendArrivalProgramSignIns
  private static let digest = String(repeating: "a", count: 64)
  private static let otherDigest = String(repeating: "b", count: 64)
  private static let root = URL(fileURLWithPath: "/fixture/app-data/tools", isDirectory: true)

  private func manifest(_ tool: String = "codex", source: Programs.Source = .vendor,
                        version: String? = "1.2.3", consent: Bool = false,
                        checksum: String? = nil) -> Programs.Manifest {
    .init(toolId: tool, source: source, package: "official-" + tool, version: version,
          executableNames: [tool], verification: .init(sha256: checksum), requiresOSConsent: consent)
  }
  private func makePrograms(_ memory: Memory, manifests: [Programs.Manifest]? = nil,
                     known: Bool = true) async throws -> Programs {
    let owner = try Programs(platform: "macos-arm64", appToolsRoot: Self.root,
                             ports: BackendCloudToolsInstallers.arrival(memory.adapter()))
    try await owner.begin(generation: "1", manifests: known ? (manifests ?? [manifest()]) : nil)
    return owner
  }
  private func makeSignIns(_ memory: AuthMemory, requirements: [SignIns.Requirement]? = [.init(provider: "codex")],
                       generation: String = "1") async throws -> SignIns {
    let owner = try SignIns(deviceId: "device-fixture", ports: memory.ports())
    try await owner.begin(generation: generation, requirements: requirements)
    return owner
  }

  @Test func missingProgramHealsAndFreshVerificationMakesItReady() async throws {
    let memory = Memory(), owner = try await makePrograms(memory)
    let before = try await owner.verify(toolId: "codex")
    #expect(before.reason == .missing)
    let after = try await owner.install(toolId: "codex")
    #expect(after.state == .ready)
    #expect((await owner.status()).ready)
    let events = await memory.events
    #expect(events == ["resolve", "inspect", "resolve", "inspect", "authorize", "stage", "codingAI", "inspect"])
    #expect(await memory.requests.count == 1)
  }

  @Test func failedVersionVerificationIsVisibleAndRetryableThenCanHeal() async throws {
    let memory = Memory(mode: .wrongVersion), owner = try await makePrograms(memory)
    let failed = try await owner.install(toolId: "codex")
    #expect(failed.state == .waiting && failed.reason == .version && failed.retryable)
    #expect(!(await owner.status()).ready)
    #expect((await memory.snapshots).last?.programs.first?.reason == .version)
    await memory.setMode(.valid)
    #expect(try await owner.install(toolId: "codex").state == .ready)
  }

  @Test func failedInstalledChecksumAndExecutableNeverCountAsReady() async throws {
    for mode in [Memory.Mode.wrongChecksum, .broken, .wrongDestination, .missingAfter] {
      let memory = Memory(mode: mode), owner = try await makePrograms(memory)
      let status = try await owner.install(toolId: "codex")
      #expect(status.state == .waiting && status.retryable)
      #expect(!(await owner.status()).ready)
    }
  }

  @Test func corruptDownloadedArtifactIsRefusedBeforeInstallerRuns() async throws {
    let memory = Memory(artifactValid: false), owner = try await makePrograms(memory)
    #expect(try await owner.install(toolId: "codex").reason == .checksum)
    #expect(await memory.requests.isEmpty)
    #expect(!(await memory.events).contains("codingAI"))
  }

  @Test func pinnedManifestHashMustMatchOfficialResolutionBeforeAnyMutation() async throws {
    let memory = Memory(), owner = try await makePrograms(memory, manifests: [manifest(checksum: Self.otherDigest)])
    #expect(try await owner.install(toolId: "codex").reason == .checksum)
    #expect(await memory.events == ["resolve"])
  }

  @Test func officialResolverCannotSubstitutePackageSourceOrPinnedVersion() async throws {
    for substitution in [Memory.Substitution.package, .source, .version] {
      let memory = Memory(substitution: substitution), owner = try await makePrograms(memory)
      #expect(try await owner.install(toolId: "codex").reason == .untrustedPackage)
      #expect(await memory.events == ["resolve"])
    }
  }

  @Test func platformPackageSelectsDeclaredOfficialArtifact() async throws {
    let memory = Memory()
    let input = Programs.Manifest(toolId: "codex", source: .vendor, package: "official-codex",
      platformPackages: ["macos-arm64": "official-codex-arm"], executableNames: ["codex"])
    let owner = try await makePrograms(memory, manifests: [input])
    #expect(try await owner.install(toolId: "codex").state == .ready)
    #expect((await memory.requests).first?.package.package == "official-codex-arm")
    #expect((await memory.requests).first?.package.version == "1.2.3")
  }

  @Test func eachCodingAIUsesAppOwnedPathAndHasNoOSPasswordOrAuthFileInput() async throws {
    let memory = Memory()
    let inputs = [manifest("claude"), manifest("codex"), manifest("gemini", source: .npm)]
    let owner = try await makePrograms(memory, manifests: inputs)
    for input in inputs { #expect(try await owner.install(toolId: input.toolId).state == .ready) }
    for request in await memory.requests {
      #expect(request.destination == .appOwned(Self.root.appendingPathComponent(request.manifest.toolId, isDirectory: true)))
      let data = try CloudWire.canonical(request.manifest)
      let wire = String(decoding: data, as: UTF8.self)
      #expect(!wire.contains("auth.json") && !wire.contains("sudo") && !wire.contains("refresh_token"))
    }
    #expect(!(await memory.events).contains("osConsent"))
    #expect(!(await memory.events).contains("helper"))
  }

  @Test func helperUsesItsOwnerAndExistingOSConsentWithoutAnAppApprovalFlow() async throws {
    let memory = Memory(consent: .waiting)
    let owner = try await makePrograms(memory, manifests: [manifest("gh", source: .brew, consent: true)])
    #expect(try await owner.install(toolId: "gh").reason == .osConsent)
    #expect(await memory.requests.isEmpty)
    #expect(await memory.events == ["resolve", "inspect", "authorize", "osConsent"])
    await memory.setConsent(.satisfied)
    #expect(try await owner.install(toolId: "gh").state == .ready)
    #expect((await memory.requests).first?.destination == .helper)
    #expect((await memory.events).contains("helper"))
  }

  @Test func deniedExistingGateDoesNotStageInstallOrAskForOSConsent() async throws {
    let memory = Memory(authorized: false)
    let owner = try await makePrograms(memory, manifests: [manifest("gh", source: .brew, consent: true)])
    #expect(try await owner.install(toolId: "gh").reason == .approval)
    #expect(await memory.events == ["resolve", "inspect", "authorize"])
  }

  @Test func installExitAndStartedStateDoNotInventSuccessfulVerification() async throws {
    for mode in [Memory.Mode.started, .blocked] {
      let memory = Memory(mode: mode), owner = try await makePrograms(memory)
      let result = try await owner.install(toolId: "codex")
      #expect(result.reason == (mode == .started ? .installing : .installFailed))
      #expect(!(await owner.status()).ready)
    }
  }

  @Test func verifiedProgramDoesNotReinstallAndVerificationDoesNotMutate() async throws {
    let memory = Memory(), owner = try await makePrograms(memory)
    _ = try await owner.install(toolId: "codex")
    _ = try await owner.install(toolId: "codex")
    _ = try await owner.verify(toolId: "codex")
    #expect(await memory.requests.count == 1)
    #expect((await memory.events).filter { $0 == "authorize" }.count == 1)
  }

  @Test func unknownAndEmptyInventoriesRemainDistinctAndConstructionDoesNothing() async throws {
    let memory = Memory(), owner = try await makePrograms(memory, known: false)
    #expect(!(await owner.status()).ready)
    #expect(await memory.events.isEmpty)
    try await owner.begin(generation: "1", manifests: [])
    #expect((await owner.status()).ready)
    await #expect(throws: Programs.Failure.unknownProgram) { try await owner.install(toolId: "codex") }
  }

  @Test func invalidIdentitiesAndDuplicateManifestsAreRefusedWithoutOutsideCalls() async throws {
    let memory = Memory(), owner = try await makePrograms(memory, manifests: [])
    await #expect(throws: Programs.Failure.invalidManifest) {
      try await owner.begin(generation: "2", manifests: [manifest(), manifest()])
    }
    let bad = Programs.Manifest(toolId: "../codex", source: .vendor, package: "official", executableNames: ["codex"])
    await #expect(throws: Programs.Failure.invalidManifest) { try await owner.begin(generation: "2", manifests: [bad]) }
    #expect(await memory.events.isEmpty)
  }

  @Test func unsupportedPlatformSourceIsVisibleWithoutCallingInstaller() async throws {
    let memory = Memory(), owner = try await makePrograms(memory, manifests: [manifest("gh", source: .winget)])
    #expect(try await owner.install(toolId: "gh").reason == .unsupported)
    #expect(await memory.events.isEmpty)
  }

  @Test func outsideErrorsAreReducedToSafeWaitingReasons() async throws {
    let memory = Memory(mode: .outsideError), owner = try await makePrograms(memory)
    let result = try await owner.install(toolId: "codex")
    #expect(result.reason == .unavailable && result.retryable)
    #expect(!(await owner.status()).ready)
  }

  @Test func existingToolsCatalogUsesSameCoordinatorAndAdvertisesOnlySupportedPins() async throws {
    let memory = Memory(), input = manifest(), owner = try await makePrograms(memory)
    let catalog = try BackendCloudToolsInstallers.arrivalCatalog(owner, manifests: [input])
    let installer = try #require(catalog["codex"])
    #expect(installer.supportsVersion("1.2.3"))
    #expect(installer.supportsVersion("*"))
    #expect(!installer.supportsVersion("9.9.9"))
    #expect(catalog.count == 1)
    #expect(await memory.events.isEmpty)
    let context = NativeRPCContext(caller: .nativeApp, ownerID: "fixture")
    #expect(try await installer.perform(context) == .completed)
    #expect(await memory.authorizationRequests == [context.requestID])
    #expect((await owner.status()).ready)
  }

  @Test func signInRowAppearsOnceThenDisappearsAfterProviderConfirms() async throws {
    let memory = AuthMemory(.deviceBoundRotatingSignIn), key = SignIns.Requirement(provider: "codex")
    let owner = try await makeSignIns(memory, requirements: [key, key])
    _ = try await owner.refresh(key); _ = try await owner.refresh(key)
    #expect((await owner.status()).rows.count == 1)
    #expect(await memory.opens == 0)
    #expect(try await owner.signIn(key).ready)
    #expect((await owner.status()).rows.isEmpty)
    #expect(await memory.opens == 1)
    _ = try await owner.signIn(key)
    #expect(await memory.opens == 1)
    #expect((await owner.status()).ready)
  }

  @Test func safeCredentialsUseExistingMergeAndNeverCreateExtraSignIns() async throws {
    let memory = AuthMemory(.safeCredentialsWaiting)
    let keys = ["codex", "gh", "npm"].map { SignIns.Requirement(provider: $0) }
    let owner = try await makeSignIns(memory, requirements: keys)
    for key in keys { _ = try await owner.refresh(key); _ = try await owner.signIn(key) }
    #expect((await owner.status()).rows.isEmpty)
    #expect(!(await owner.status()).ready)
    #expect(await memory.opens == 0)
    await memory.set(.signedIn)
    for key in keys { #expect(try await owner.refresh(key).ready) }
    #expect((await owner.status()).ready)
    #expect(await memory.opens == 0)
  }

  @Test func providerFlowOpeningIsNotProofOfSignIn() async throws {
    let memory = AuthMemory(.deviceBoundRotatingSignIn, completes: false), owner = try await makeSignIns(memory)
    let result = try await owner.signIn(.init(provider: "codex"))
    #expect(result.waiting == .providerSignIn && !result.ready)
    #expect((await owner.status()).rows.count == 1)
  }

  @Test func signInApprovalDenialNeverOpensProvider() async throws {
    let memory = AuthMemory(.deviceBoundRotatingSignIn, authorized: false), owner = try await makeSignIns(memory)
    #expect(try await owner.signIn(.init(provider: "codex")).waiting == .approval)
    #expect(await memory.opens == 0)
  }

  @Test func statusAndRestoreNeverOpenSignInInstallAProgramOrStartAnAITurn() async throws {
    let programsMemory = Memory(), programs = try await makePrograms(programsMemory)
    let auth = AuthMemory(.deviceBoundRotatingSignIn), signIns = try await makeSignIns(auth)
    _ = await programs.status(); _ = await signIns.status()
    _ = try await signIns.refresh(.init(provider: "codex"))
    #expect(await programsMemory.events.isEmpty)
    #expect(await auth.events == ["inspect"])
    #expect(await auth.opens == 0)
    // No turn/send/session callback exists in either port, even when a provider reports ready.
    await auth.set(.signedIn)
    _ = try await signIns.refresh(.init(provider: "codex"))
    #expect(await auth.events == ["inspect", "inspect"])
  }

  @Test func deviceStateContainsNoCredentialsAndIsNotRestoredFromAnotherDevice() async throws {
    let memory = AuthMemory(.deviceBoundRotatingSignIn), owner = try await makeSignIns(memory)
    _ = try await owner.refresh(.init(provider: "codex"))
    let row = try #require((await owner.status()).rows.first)
    let wire = try CloudWire.decode(CloudValue.self, from: CloudWire.canonical(row)).raw
    #expect(Set(wire.fields?.map(\.key) ?? []) == ["provider", "profileId", "state", "deviceId"])
    #expect(wire["deviceId"].string == "device-fixture")
    #expect(wire["state"].string == "needsSignIn")
    try await owner.begin(generation: "2", requirements: [.init(provider: "codex")])
    #expect((await owner.status()).rows.isEmpty)
    #expect(!(await owner.status()).ready)
  }

  @Test func readinessBarrierRequiresProgramsSettingsProviderAndSameGeneration() async throws {
    let memory = Memory(), programs = try await makePrograms(memory)
    let auth = AuthMemory(.signedIn), signIns = try await makeSignIns(auth)
    let settings = BackendArrivalAISettings()
    await #expect(throws: Programs.Failure.notReady) {
      try await programs.beforeFirstLocalSession(provider: "codex", settings: settings, signIns: signIns)
    }
    _ = try await programs.install(toolId: "codex")
    try await settings.begin(generation: "1", requirements: [])
    // A known empty requirement list is still unverified until a complete catalog is placed.
    await #expect(throws: BackendArrivalAISettings.Failure.settingsNotReady) {
      try await programs.beforeFirstLocalSession(provider: "codex", settings: settings, signIns: signIns)
    }
    try await readySettings(settings)
    await #expect(throws: SignIns.Failure.notReady) {
      try await programs.beforeFirstLocalSession(provider: "codex", settings: settings, signIns: signIns)
    }
    _ = try await signIns.refresh(.init(provider: "codex"))
    try await programs.beforeFirstLocalSession(provider: "codex", settings: settings, signIns: signIns)
    try await signIns.begin(generation: "2", requirements: [.init(provider: "codex")])
    _ = try await signIns.refresh(.init(provider: "codex"))
    await #expect(throws: Programs.Failure.notReady) {
      try await programs.beforeFirstLocalSession(provider: "codex", settings: settings, signIns: signIns)
    }
  }

  @Test func concurrentInstallsJoinWithoutDuplicateWritesAndBlockSelectionChange() async throws {
    let gate = Gate(), memory = Memory(gate: gate), owner = try await makePrograms(memory)
    let first = Task { try await owner.install(toolId: "codex") }
    await gate.entered()
    #expect(try await owner.install(toolId: "codex").reason == .installing)
    await #expect(throws: Programs.Failure.busy) { try await owner.begin(generation: "2", manifests: []) }
    await gate.release()
    #expect(try await first.value.state == .ready)
    #expect(await memory.requests.count == 1)
  }

  @Test func cancellationStopsBeforeAnyPackageWrite() async throws {
    let gate = Gate(), memory = Memory(gate: gate), owner = try await makePrograms(memory)
    let task = Task { try await owner.install(toolId: "codex") }
    await gate.entered()
    task.cancel()
    await gate.release()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await memory.requests.isEmpty)
    #expect((await owner.status()).programs.first?.reason == .cancelled)
  }

  @Test func codingAIManifestCannotTriggerPrivilegedOSConsent() async throws {
    let memory = Memory(), owner = try await makePrograms(memory, manifests: [manifest(consent: true)])
    #expect(try await owner.install(toolId: "codex").reason == .unsupported)
    #expect(await memory.events.isEmpty)
  }

  @Test func providerAndProfileReadinessDoNotBorrowAnotherProfilesSignIn() async throws {
    let memory = AuthMemory(.signedIn)
    let owner = try await makeSignIns(memory, requirements: [.init(provider: "codex", profileId: "work"), .init(provider: "codex")])
    _ = try await owner.refresh(.init(provider: "codex", profileId: "work"))
    try await owner.beforeFirstLocalSession(provider: "codex", profileId: "work")
    await #expect(throws: SignIns.Failure.notReady) { try await owner.beforeFirstLocalSession(provider: "codex") }
    #expect(!(await owner.status()).ready)
  }

  @Test func unrelatedHelperDoesNotBlockTheVerifiedProvidersFirstSession() async throws {
    let memory = Memory(), programs = try await makePrograms(memory, manifests: [manifest(), manifest("gh", source: .brew)])
    _ = try await programs.install(toolId: "codex")
    let auth = AuthMemory(.notRequired), signIns = try await makeSignIns(auth)
    _ = try await signIns.refresh(.init(provider: "codex"))
    let settings = BackendArrivalAISettings()
    try await settings.begin(generation: "1", requirements: [])
    try await readySettings(settings)
    #expect(!(await programs.status()).ready)
    try await programs.beforeFirstLocalSession(provider: "codex", settings: settings, signIns: signIns)
  }

  @Test func unknownSignInInventoryAndProviderProbeFailureNeverClaimReadiness() async throws {
    let memory = AuthMemory(.unavailable), owner = try await makeSignIns(memory, requirements: nil)
    #expect(!(await owner.status()).ready)
    await #expect(throws: SignIns.Failure.unknownProvider) { try await owner.refresh(.init(provider: "codex")) }
    try await owner.begin(generation: "1", requirements: [.init(provider: "codex")])
    #expect(try await owner.refresh(.init(provider: "codex")).waiting == .unavailable)
    #expect((await owner.status()).rows.isEmpty)
    #expect(await memory.opens == 0)
    try await owner.begin(generation: "1", requirements: [])
    #expect((await owner.status()).ready)
  }

  @Test func perDeviceMarksAndKindOffPreventAutomaticReinstallationWithoutTravelling() async throws {
    for disposition in [Programs.Disposition.notOnThisDevice, .syncOff] {
      let memory = Memory(disposition: disposition), owner = try await makePrograms(memory)
      let status = try await owner.install(toolId: "codex")
      #expect(status.reason == (disposition == .syncOff ? .syncOff : .notOnThisDevice))
      #expect(!status.retryable)
      let snapshot = await owner.status()
      #expect(snapshot.requiredSetComplete && !snapshot.ready)
      #expect(await memory.events.isEmpty)
      // A different/new device's released store starts required, without this device's marks.
      let newMemory = Memory(), newOwner = try await makePrograms(newMemory)
      #expect(try await newOwner.install(toolId: "codex").state == .ready)
    }
  }

  @Test func backgroundInstallRemainsFencedUntilExistingInstallerFinishes() async throws {
    let memory = Memory(mode: .started), owner = try await makePrograms(memory)
    #expect(try await owner.install(toolId: "codex").reason == .installing)
    #expect(try await owner.install(toolId: "codex").reason == .installing)
    #expect(try await owner.verify(toolId: "codex").reason == .installing)
    #expect(await memory.requests.count == 1)
    await #expect(throws: Programs.Failure.busy) { try await owner.begin(generation: "2", manifests: []) }
    let operationId = try #require((await memory.requests).first?.operationId)
    // A finished-but-missing executable becomes a visible failure, never a fake success.
    #expect(try await owner.installerDidFinish(toolId: "codex", operationId: operationId).reason == .missing)
    await memory.setMode(.valid)
    #expect(try await owner.install(toolId: "codex").state == .ready)
    #expect(await memory.requests.count == 2)
  }

  @Test func catalogCallbackCannotInstallAReplacedManifest() async throws {
    let memory = Memory(), input = manifest(), owner = try await makePrograms(memory)
    let installer = try #require(BackendCloudToolsInstallers.arrivalCatalog(owner, manifests: [input])["codex"])
    try await owner.begin(generation: "2", manifests: [manifest(version: "2.0.0")])
    await #expect(throws: Programs.Failure.selectionChanged) {
      try await installer.perform(NativeRPCContext(caller: .nativeApp, ownerID: "fixture"))
    }
    #expect(await memory.events.isEmpty)
  }

  @Test func installerFinishEventBeforeStartedAnswerIsNotLost() async throws {
    let memory = Memory(mode: .started), owner = try await makePrograms(memory)
    await memory.onInstall { [weak owner] request in
      guard let owner else { return }
      _ = try await owner.installerDidFinish(toolId: "codex", operationId: request.operationId)
    }
    #expect(try await owner.install(toolId: "codex").reason == .missing)
    // The early completion released the fence, so a later manifest can be selected.
    try await owner.begin(generation: "2", manifests: [])
    #expect((await owner.status()).ready)
  }

  @Test func staleInstallerCompletionCannotReleaseCurrentPendingWrite() async throws {
    let memory = Memory(mode: .started), owner = try await makePrograms(memory)
    _ = try await owner.install(toolId: "codex")
    _ = try await owner.installerDidFinish(toolId: "codex", operationId: UUID())
    #expect(try await owner.install(toolId: "codex").reason == .installing)
    #expect(await memory.requests.count == 1)
  }

  @Test func finishArrivingDuringProgressPublicationStillVerifiesAndReleasesFence() async throws {
    let memory = Memory(mode: .started), owner = try await makePrograms(memory)
    await memory.onPublish { [weak owner, weak memory] snapshot in
      guard snapshot.programs.first?.reason == .installing, let owner, let memory,
            let operationId = (await memory.requests).first?.operationId else { return }
      do { _ = try await owner.installerDidFinish(toolId: "codex", operationId: operationId) }
      catch { await memory.recordPublishFailure() }
    }
    #expect(try await owner.install(toolId: "codex").reason == .missing)
    #expect(!(await memory.publishFailed))
    try await owner.begin(generation: "2", manifests: [])
  }

  private func readySettings(_ settings: BackendArrivalAISettings) async throws {
    let paths = try BackendArrivalPaths(anchors: [.init(identity: PortablePath(anchor: .home), localPath: "/fixture/home")],
                                        inspect: { _ in .missing }, entries: { _ in [] })
    let unused = BackendArrivalAISettings.Failure.invalidRecord
    let ports = BackendArrivalAISettings.PlacePorts(paths: paths, current: { _ in throw unused },
      unlock: { _ in throw unused }, instanceHook: { _ in throw unused }, commit: { _ in throw unused },
      readBack: { _ in throw unused }, asset: { _ in throw unused }, readAsset: { _ in throw unused })
    _ = try await settings.place(.init(records: [], complete: true), generation: "1", ports: ports)
  }

  private actor Gate {
    private var reached = false
    private var released = false
    private var observer: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func suspend() async {
      reached = true; observer?.resume(); observer = nil
      if !released { await withCheckedContinuation { waiter = $0 } }
    }
    func entered() async {
      if !reached { await withCheckedContinuation { observer = $0 } }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
  }

  private actor Memory {
    enum Mode: Equatable, Sendable { case valid, wrongVersion, wrongChecksum, broken, wrongDestination, missingAfter, started, blocked, outsideError }
    enum Substitution: Sendable { case package, source, version }
    enum Outside: Error { case syntheticProviderFailure }
    var mode: Mode
    let artifactValid: Bool
    var disposition: Programs.Disposition
    let authorized: Bool
    var consent: Programs.Consent
    let substitution: Substitution?
    let gate: Gate?
    var events: [String] = []
    var requests: [Programs.Request] = []
    var authorizationRequests: [UUID] = []
    var snapshots: [Programs.Snapshot] = []
    var publishFailed = false
    private var installed: [String: Programs.Observation] = [:]
    private var installEvent: (@Sendable (Programs.Request) async throws -> Void)?
    private var publishEvent: (@Sendable (Programs.Snapshot) async -> Void)?
    init(mode: Mode = .valid, artifactValid: Bool = true, disposition: Programs.Disposition = .required, authorized: Bool = true,
         consent: Programs.Consent = .satisfied, substitution: Substitution? = nil, gate: Gate? = nil) {
      self.mode = mode; self.artifactValid = artifactValid; self.disposition = disposition; self.authorized = authorized
      self.consent = consent; self.substitution = substitution; self.gate = gate
    }
    func setMode(_ value: Mode) { mode = value }
    func recordPublishFailure() { publishFailed = true }
    func onInstall(_ event: @escaping @Sendable (Programs.Request) async throws -> Void) { installEvent = event }
    func onPublish(_ event: @escaping @Sendable (Programs.Snapshot) async -> Void) { publishEvent = event }
    func setConsent(_ value: Programs.Consent) { consent = value }
    nonisolated func adapter() -> BackendCloudToolsInstallers.Arrival {
      .init(disposition: { _ in await self.disposition }, resolveOfficial: { try await self.resolve($0, $1) }, observe: { await self.inspect($0) },
        authorize: { request, context in await self.authorize(request, context: context) }, osConsent: { await self.osConsent($0) },
        stageVerified: { await self.stage($0) }, codingAI: { request, _ in try await self.install(request, route: "codingAI") },
        helper: { request, _ in try await self.install(request, route: "helper") }, changed: { await self.changed($0) })
    }
    func resolve(_ manifest: Programs.Manifest, _ platform: String) async throws -> Programs.Package {
      events.append("resolve")
      if let gate { await gate.suspend() }
      return .init(source: substitution == .source ? .npm : manifest.source,
        package: substitution == .package ? "other-package" : (manifest.platformPackages[platform] ?? manifest.package),
        version: substitution == .version ? "9.9.9" : "1.2.3", sha256: ArrivalProgramInstallTests.digest, artifactId: "fixture-artifact")
    }
    func inspect(_ request: Programs.Request) -> Programs.Observation? {
      events.append("inspect"); return installed[request.manifest.toolId]
    }
    func authorize(_ request: Programs.Request, context: NativeRPCContext?) -> Bool {
      events.append("authorize")
      if let context { authorizationRequests.append(context.requestID) }
      return authorized
    }
    func osConsent(_ request: Programs.Request) -> Programs.Consent { events.append("osConsent"); return consent }
    func stage(_ request: Programs.Request) -> Programs.Artifact {
      events.append("stage")
      return .init(reference: "fixture-staged-artifact", sha256: artifactValid ? ArrivalProgramInstallTests.digest : ArrivalProgramInstallTests.otherDigest)
    }
    func install(_ request: Programs.Request, route: String) async throws -> Programs.InstallResult {
      events.append(route); requests.append(request)
      try await installEvent?(request)
      if mode == .outsideError { throw Outside.syntheticProviderFailure }
      if mode == .started { return .started }
      if mode == .blocked { return .blocked }
      if mode != .missingAfter {
        let root: URL
        switch request.destination {
        case .appOwned(let path): root = path
        case .helper: root = URL(fileURLWithPath: "/fixture/helper/bin")
        }
        installed[request.manifest.toolId] = .init(version: mode == .wrongVersion ? "0.0.1" : "1.2.3",
          packageSHA256: mode == .wrongChecksum ? ArrivalProgramInstallTests.otherDigest : ArrivalProgramInstallTests.digest,
          executableName: request.manifest.toolId,
          executable: mode == .wrongDestination ? URL(fileURLWithPath: "/fixture/global/bin/tool") : root.appendingPathComponent(request.manifest.toolId),
          packageVerified: true, executableVerified: mode != .broken)
      }
      return .completed
    }
    func changed(_ value: Programs.Snapshot) async { snapshots.append(value); await publishEvent?(value) }
  }

  private actor AuthMemory {
    private var inspection: SignIns.Inspection
    let completes: Bool
    let authorized: Bool
    var opens = 0
    var events: [String] = []
    init(_ inspection: SignIns.Inspection, completes: Bool = true, authorized: Bool = true) {
      self.inspection = inspection; self.completes = completes; self.authorized = authorized
    }
    func set(_ value: SignIns.Inspection) { inspection = value }
    nonisolated func ports() -> SignIns.Ports {
      .init(inspect: { _ in await self.inspect() }, authorize: { _, _ in await self.authorize() },
            openProviderSignIn: { _ in await self.open() }, changed: { _ in })
    }
    func inspect() -> SignIns.Inspection { events.append("inspect"); return inspection }
    func authorize() -> Bool { events.append("authorize"); return authorized }
    func open() { events.append("openProviderSignIn"); opens += 1; if completes { inspection = .signedIn } }
  }
}
