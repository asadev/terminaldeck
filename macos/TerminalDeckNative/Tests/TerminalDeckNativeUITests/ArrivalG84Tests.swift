import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
import TerminalDeckNativeCore

final class ArrivalG84Tests: XCTestCase, @unchecked Sendable {
  private typealias Resolved = BackendArrivalResolvedLaunch
  private typealias Manifest = BackendArrivalPrograms.Manifest
  private enum Refusal: Error { case unavailable, grantRevoked }

  private actor Pause {
    private var entered = false
    private var observer: CheckedContinuation<Void, Never>?
    private var held: CheckedContinuation<Void, Never>?
    func wait() async {
      entered = true
      observer?.resume()
      observer = nil
      await withCheckedContinuation { held = $0 }
    }
    func started() async {
      if entered { return }
      await withCheckedContinuation { observer = $0 }
    }
    func release() { held?.resume(); held = nil }
  }

  private actor Probe {
    var commands: [String] = []
    var pathReads = 0
    var broken = Set<String>()
    var pause: Pause?
    func path(_ path: String) -> String { pathReads += 1; return path }
    func run(_ command: String) async -> (ok: Bool, line: String?) {
      commands.append(command)
      if let pause { self.pause = nil; await pause.wait() }
      return (!broken.contains(command), broken.contains(command) ? "fixture launcher failed" : "1.2.3")
    }
    func fail(_ command: String) { broken.insert(command) }
    func hold(_ pause: Pause) { self.pause = pause }
    func counts() -> (commands: Int, paths: Int) { (commands.count, pathReads) }
  }

  /// Test supplier only. Uses the real private-record persistence adapter and
  /// synthetic declared metadata; it is never a production owner/default.
  private actor MetadataOwner {
    struct Record: Codable, Sendable {
      var subject: String
      var project: String
      var revision: String
      var login: BackendAccountProfile?
      var home: BackendAccountProfile?
      var helpers: [Manifest]
      var complete: Bool
    }
    let persistence: BackendTaskPersistence
    private var selections = 0
    private var reads = 0
    private var authorized = true
    private var pause: Pause?
    private var redirect = false
    private(set) var seenContext: [String: String] = [:]
    init(directory: URL, record: Record) throws {
      persistence = try .init(directory: directory, ownership: .exclusive)
      try persistence.writeBytes("metadata.json", data: JSONEncoder().encode(record))
    }
    private func record() throws -> Record {
      guard let value = try persistence.read("metadata.json") else { throw Refusal.unavailable }
      return try JSONDecoder().decode(Record.self, from: value.encodedJSON())
    }
    func edit(_ operation: @Sendable (inout Record) -> Void) throws {
      var record = try record()
      operation(&record)
      try persistence.writeBytes("metadata.json", data: JSONEncoder().encode(record))
    }
    func revoke() { authorized = false }
    func hold(_ pause: Pause) { self.pause = pause }
    func redirectFolder() { redirect = true }
    func unreadable() throws { try persistence.writeBytes("metadata.json", data: Data("invalid JSON".utf8)) }
    func missing() throws { try FileManager.default.removeItem(at: persistence.file("metadata.json")) }
    func counts() -> (selections: Int, reads: Int) { (selections, reads) }
    private func snapshot(_ input: BackendCreateSessionInput, context: BackendLaunchContext) throws -> Resolved.Snapshot {
      guard authorized else { throw Refusal.grantRevoked }
      let record = try record()
      guard input.projectId == nil || input.projectId == record.project,
        input.profileId == nil || input.profileId == record.login?.id else { throw Refusal.unavailable }
      var pinned = input
      pinned.projectId = record.project
      pinned.profileId = record.login?.id
      pinned.homeProfileId = record.home?.id ?? input.homeProfileId
      if redirect { pinned.cwd += "/different" }
      seenContext = context.environmentOverrides
      return .init(subject: record.subject, input: pinned, login: record.login, home: record.home,
        projectRevision: record.revision, helpers: record.helpers, complete: record.complete)
    }
    func select(_ input: BackendCreateSessionInput, context: BackendLaunchContext) throws -> Resolved.Snapshot {
      selections += 1
      return try snapshot(input, context: context)
    }
    func current(_ selected: Resolved.Snapshot, context: BackendLaunchContext) async throws -> Resolved.Snapshot {
      reads += 1
      if let pause { self.pause = nil; await pause.wait() }
      return try snapshot(selected.input, context: context)
    }
  }

  private struct Fixture: Sendable {
    let root: URL
    let providers: BackendNativeProviders
    let state: NativeStateStore
    let owner: MetadataOwner
    let authority: BackendArrivalW4AI.Authority
    let probe: Probe
    let binding: UUID
    let input: BackendCreateSessionInput
    func remove() { try? FileManager.default.removeItem(at: root) }
    func executable(_ id: String, folder: String? = nil) throws -> URL {
      let file = root.appendingPathComponent(folder ?? "tools/\(id)", isDirectory: true).appendingPathComponent(id)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      // Never executed: the resolver's process port is injected in every fixture.
      try Data("inert fixture executable".utf8).write(to: file)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
      return file
    }
    func resolve() async throws -> Resolved { try await providers.arrivalResolve(input, context: .init()) }
  }

  private static func helper(_ id: String = "project-helper", version: String = "1.2.3") -> Manifest {
    .init(toolId: id, source: .npm, package: "@fixture/" + id, version: version,
      executableNames: [id], verification: .init(sha256: String(repeating: "a", count: 64)))
  }

  private static func capabilities(enabled: Bool = true, entitled: Bool = true) throws -> ArrivalCapabilities {
    .init(requestId: UUID().uuidString, protocolName: CloudArrivalWire.protocolName,
      enabled: enabled, storageEntitled: entitled, formats: ["td-bundle-2", "td-index-2"],
      maxPartBytes: try .init(67_108_864), maxParts: 10_000, transfersPerDevice: 8, transfersPerAccount: 32,
      openUploadsPerDevice: 16, controlBodyBytes: 4_194_304, storageLimitBytes: try .init(1_000_000),
      storedBytes: .zero, reservedBytes: .zero,
      unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
  }

  private func fixture(provider: String = "codex", helpers: [Manifest] = [ArrivalG84Tests.helper()], bind: Bool = true) async throws -> Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ArrivalG84-" + UUID().uuidString,
      isDirectory: true).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let state = NativeStateStore()
    _ = try await state.setPreferences(.object([.init("defaultProvider", .string(provider))]))
    let authority = BackendArrivalW4AI.Authority(subject: "synthetic-account", deviceId: UUID().uuidString,
      lifetime: CloudArrivalWriteLifetime(), check: {})
    let probe = Probe()
    let providers = try BackendNativeProviders(store: state, dataRoot: root,
      inheritedEnvironment: ["SHELL": root.appendingPathComponent("missing-shell").path], home: root.path,
      runner: BackendCommandRunner(), loginPath: { await probe.path(root.path) },
      binaryProbe: { command, _ in await probe.run(command) })
    let login: BackendAccountProfile? = BackendCreateSessionInput.chatProviders.contains(provider)
      ? .init(id: "selected-login", name: "Fixture", provider: provider, configDir: root.appendingPathComponent("profile").path,
        system: false, color: "", createdAt: 1) : nil
    let owner = try MetadataOwner(directory: root.appendingPathComponent("owner"), record: .init(
      subject: authority.subject, project: "registered-project", revision: "original-helper-revision",
      login: login, home: nil, helpers: helpers, complete: true))
    let binding = UUID()
    if bind {
      try await providers.bindArrivalMetadata(id: binding, owners: .init(authority: authority, capabilities: try Self.capabilities(),
        select: { input, _, context in try await owner.select(input, context: context) },
        current: { selected, context in try await owner.current(selected, context: context) }))
    }
    return .init(root: root, providers: providers, state: state, owner: owner,
      authority: authority, probe: probe, binding: binding, input: .init(cwd: root.appendingPathComponent("project").path))
  }

  private func refuses<T>(_ work: () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await work(); XCTFail("Expected a refusal", file: file, line: line) }
    catch { /* Expected failure is asserted by reaching this branch. */ }
  }
  private func cancelled<T>(_ work: () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await work(); XCTFail("Expected cancellation", file: file, line: line) }
    catch { XCTAssertTrue(error is CancellationError, file: file, line: line) }
  }

  func testMetadataSelectionPrecedesAnyBinaryOrLoginPathProbe() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve()
    XCTAssertEqual(resolved.input.provider, "codex")
    XCTAssertEqual(resolved.input.profileId, "selected-login")
    XCTAssertEqual(resolved.input.projectId, "registered-project")
    XCTAssertEqual(resolved.requirements.programs, ["codex", "project-helper"])
    let probes = await f.probe.counts()
    XCTAssertEqual(probes.commands, 0)
    XCTAssertEqual(probes.paths, 0)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("tools/codex/codex").path))
  }

  func testEachAppOwnedPhysicalExecutableParticipatesWithoutGlobalLink() async throws {
    // Expanded cases: claude, codex, gemini (3).
    for id in ["claude", "codex", "gemini"] {
      let f = try await fixture(provider: id); defer { f.remove() }
      let file = try f.executable(id)
      let binary = await f.providers.resolveBinary(id, path: f.root.path)
      XCTAssertEqual(binary.runnable, file.path)
      XCTAssertNil(binary.onPath)
      XCTAssertFalse(binary.broken)
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent(".local/bin/" + id).path))
      let seen = await f.probe.commands
      XCTAssertEqual(seen, [file.path])
    }
  }

  func testBrokenPathCopyFallsBackToAppPhysicalCopy() async throws {
    let f = try await fixture(); defer { f.remove() }
    let broken = try f.executable("codex", folder: "bin")
    let app = try f.executable("codex")
    await f.probe.fail(broken.path)
    let answer = await f.providers.resolveBinary("codex", path: broken.deletingLastPathComponent().path)
    XCTAssertEqual(answer.onPath, broken.path)
    XCTAssertEqual(answer.runnable, app.path)
    XCTAssertTrue(answer.usedAlternate)
  }

  func testExistingRunnablePathChoiceKeepsLegacyPriority() async throws {
    let f = try await fixture(); defer { f.remove() }
    let pathCopy = try f.executable("codex", folder: "bin")
    _ = try f.executable("codex")
    let answer = await f.providers.resolveBinary("codex", path: pathCopy.deletingLastPathComponent().path)
    XCTAssertEqual(answer.runnable, pathCopy.path)
    let probes = await f.probe.commands
    XCTAssertEqual(probes, [pathCopy.path])
  }

  func testLegacyResolutionUsesAppExecutableWithoutArrivalBinding() async throws {
    let f = try await fixture(bind: false); defer { f.remove() }
    let executable = try f.executable("codex")
    let provider = try await f.providers.resolve(.init(cwd: f.input.cwd, provider: "codex"), loginPath: f.root.path)
    XCTAssertEqual(provider.command, executable.path)
    let owners = await f.owner.counts()
    XCTAssertEqual(owners.selections, 0)
    XCTAssertEqual(owners.reads, 0)
  }

  func testCachedMissingAnswerDoesNotHideNewlyArrivedPhysicalExecutable() async throws {
    let f = try await fixture(); defer { f.remove() }
    let missing = await f.providers.resolveBinary("codex", path: f.root.path)
    XCTAssertNil(missing.runnable)
    let file = try f.executable("codex")
    let installed = await f.providers.resolveBinary("codex", path: f.root.path)
    XCTAssertEqual(installed.runnable, file.path)
  }

  func testAppFoldersJoinPathOnlyWhenPresentAndAreNotDuplicated() async throws {
    let f = try await fixture(); defer { f.remove() }
    let before = try await f.providers.loginPath()
    XCTAssertEqual(before, f.root.path)
    let file = try f.executable("codex")
    let path = try await f.providers.loginPath()
    XCTAssertEqual(path.components(separatedBy: ":").filter { $0 == file.deletingLastPathComponent().path }.count, 1)
    let provider = try await f.providers.resolve(.init(cwd: f.input.cwd, provider: "codex"), loginPath: path)
    XCTAssertEqual(provider.command, file.path)
  }

  func testChangedDefaultCannotReplaceSelectedProviderAfterWait() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve()
    let file = try f.executable("codex")
    _ = try await f.state.setPreferences(.object([.init("defaultProvider", .string("claude"))]))
    let provider = try await resolved.withValue {
      try await f.providers.resolve(resolved.input, loginPath: f.root.path)
    }
    XCTAssertEqual(provider.id, "codex")
    XCTAssertEqual(provider.command, file.path)
    let calls = await f.owner.counts()
    XCTAssertEqual(calls.selections, 1)
  }

  func testSavedAgentProviderIsMetadataWithoutExecutable() async throws {
    let f = try await fixture(); defer { f.remove() }
    _ = try await f.state.setPreferences(.object([.init("defaultProvider", .string("claude"))]))
    var input = f.input
    input.agentSettings = .init(provider: "codex")
    let resolved = try await f.providers.arrivalResolve(input, context: .init())
    XCTAssertEqual(resolved.input.provider, "codex")
    XCTAssertEqual(resolved.input.agentSettings, input.agentSettings)
    let counts = await f.probe.counts()
    XCTAssertEqual(counts.commands, 0)
  }

  func testConflictingExplicitProviderAndSavedAgentRefuseBeforeOwnerSelection() async throws {
    let f = try await fixture(); defer { f.remove() }
    var input = f.input
    input.provider = "claude"
    input.agentSettings = .init(provider: "codex")
    await refuses { try await f.providers.arrivalResolve(input, context: .init()) }
    let calls = await f.owner.counts()
    XCTAssertEqual(calls.selections, 0)
  }

  func testExactRequirementsAndInputSurviveExistingGate() async throws {
    let f = try await fixture(helpers: [Self.helper("node"), Self.helper("project-helper")]); defer { f.remove() }
    let resolved = try await f.resolve()
    let gate = NativeArrivalE2LaunchGate(), pause = Pause()
    let launch = Task {
      try await resolved.withValue {
        let before = try BackendArrivalB5LaunchScope.current()
        try await gate.wait { await pause.wait() }
        try await resolved.revalidate()
        let after = try BackendArrivalB5LaunchScope.current()
        return (before, after, BackendArrivalResolvedLaunch.current?.input)
      }
    }
    await pause.started()
    let probes = await f.probe.counts()
    XCTAssertEqual(probes.commands, 0)
    await pause.release()
    let (before, after, input) = try await launch.value
    XCTAssertEqual(before.programs, ["codex", "node", "project-helper"])
    XCTAssertEqual(after.programs, before.programs)
    XCTAssertEqual(after.providers, [.init(provider: "codex", profileId: "selected-login")])
    XCTAssertEqual(after.settingsProviders, before.settingsProviders)
    XCTAssertEqual(after.projectId, "registered-project")
    XCTAssertEqual(input, resolved.input)
    XCTAssertNil(BackendArrivalResolvedLaunch.current)
    XCTAssertThrowsError(try BackendArrivalB5LaunchScope.current())
    await gate.stop()
  }

  func testHelperVersionChangeWhileWaitingRefusesRatherThanReselects() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve()
    try await f.owner.edit { $0.helpers = [Self.helper(version: "2.0.0")] }
    await refuses { try await resolved.revalidate() }
    let counts = await f.owner.counts()
    XCTAssertEqual(counts.selections, 1)
    XCTAssertEqual(resolved.requirements.programs, ["codex", "project-helper"])
  }

  func testChangedHelperOriginalRevisionRefusesEvenWithSameProgramNames() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve()
    try await f.owner.edit { $0.revision = "replaced-original" }
    await refuses { try await resolved.revalidate() }
  }

  func testChangedHelperDigestRefusesEvenWhenProgramAndVersionMatch() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve()
    try await f.owner.edit {
      $0.helpers = [.init(toolId: "project-helper", source: .npm, package: "@fixture/project-helper", version: "1.2.3",
        executableNames: ["project-helper"], verification: .init(sha256: String(repeating: "b", count: 64)))]
    }
    await refuses { try await resolved.revalidate() }
  }

  func testIncompleteHelperInventoryIsNotTrueZero() async throws {
    let f = try await fixture(helpers: []); defer { f.remove() }
    try await f.owner.edit { $0.complete = false }
    await refuses { try await f.resolve() }
    try await f.owner.edit { $0.complete = true }
    let resolved = try await f.resolve()
    XCTAssertEqual(resolved.requirements.programs, ["codex"])
  }

  func testUnreadableAndMissingHelperSourcesNeverBecomeZero() async throws {
    // Expanded cases: invalid JSON, absent source (2).
    for missing in [false, true] {
      let f = try await fixture(helpers: []); defer { f.remove() }
      if missing { try await f.owner.missing() } else { try await f.owner.unreadable() }
      await refuses { try await f.resolve() }
      let probes = await f.probe.counts()
      XCTAssertEqual(probes.commands, 0)
    }
  }

  func testMissingLoginMetadataCannotGuessSystemAccount() async throws {
    let f = try await fixture(); defer { f.remove() }
    try await f.owner.edit { $0.login = nil }
    await refuses { try await f.resolve() }
    let probes = await f.probe.counts()
    XCTAssertEqual(probes.commands, 0)
  }

  func testChangedLoginRefusesInsteadOfChoosingSystemDefault() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve()
    try await f.owner.edit { $0.login?.id = "different-login" }
    await refuses { try await resolved.revalidate() }
  }

  func testChangedAccountHomeRefusesEvenWhenProfileIDMatches() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve()
    try await f.owner.edit { $0.login?.configDir += "/changed" }
    await refuses { try await resolved.revalidate() }
  }

  func testForeignAccountMetadataRefuses() async throws {
    let f = try await fixture(); defer { f.remove() }
    try await f.owner.edit { $0.subject = "another-account" }
    await refuses { try await f.resolve() }
  }

  func testRevokedOriginalCallerGrantRefusesWithoutProviderProbe() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve()
    await f.owner.revoke()
    await refuses { try await resolved.revalidate() }
    let counts = await f.probe.counts()
    XCTAssertEqual(counts.commands, 0)
  }

  func testUnknownRegisteredProjectIsNotPromotedFromSessionFolder() async throws {
    let f = try await fixture(); defer { f.remove() }
    var input = f.input
    input.projectId = "unknown-project"
    await refuses { try await f.providers.arrivalResolve(input, context: .init()) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: input.cwd))
  }

  func testProviderCannotRedirectAuthorizedWorkingFolder() async throws {
    let f = try await fixture(); defer { f.remove() }
    await f.owner.redirectFolder()
    await refuses { try await f.resolve() }
  }

  func testDuplicateAndMalformedRegisteredHelpersRefuse() async throws {
    // Expanded cases: duplicate tool ID, malformed executable (2).
    for helpers in [[Self.helper(), Self.helper()],
      [Manifest(toolId: "project-helper", source: .npm, package: "fixture", executableNames: ["../other"])]] {
      let f = try await fixture(helpers: helpers); defer { f.remove() }
      await refuses { try await f.resolve() }
    }
  }

  func testOffLegacyFreeAndAbsentOwnerHaveNoMetadataOrProcessEffects() async throws {
    // Expanded cases: advertised off, legacy absent capability, free, absent owner (4).
    let states: [ArrivalCapabilities?] = [try Self.capabilities(enabled: false), nil,
      try Self.capabilities(entitled: false), try Self.capabilities()]
    for (index, capabilities) in states.enumerated() {
      let f = try await fixture(bind: false); defer { f.remove() }
      if index != 3 {
        await refuses {
          try await f.providers.bindArrivalMetadata(id: f.binding, owners: .init(authority: f.authority,
            capabilities: capabilities, select: { input, _, context in try await f.owner.select(input, context: context) },
            current: { selected, context in try await f.owner.current(selected, context: context) }))
        }
      }
      await refuses { try await f.resolve() }
      let owners = await f.owner.counts(), probes = await f.probe.counts()
      XCTAssertEqual(owners.selections, 0)
      XCTAssertEqual(owners.reads, 0)
      XCTAssertEqual(probes.commands, 0)
      XCTAssertEqual(probes.paths, 0)
    }
  }

  func testChangedLaunchSelectionRefusesBeforeAnyRunnableProbe() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve()
    // Expanded cases: provider, login, project, working folder (4).
    for field in ["provider", "login", "project", "folder"] {
      var input = resolved.input
      switch field {
      case "provider": input.provider = "claude"
      case "login": input.profileId = "other-login"
      case "project": input.projectId = "other-project"
      default: input.cwd += "/other"
      }
      let changed = input
      await refuses {
        try await resolved.withValue { try await f.providers.resolve(changed, loginPath: f.root.path) }
      }
    }
    let probes = await f.probe.counts()
    XCTAssertEqual(probes.commands, 0)
  }

  func testOwnerCannotReplaceExplicitLoginOrHome() async throws {
    // Expanded cases: explicit serving login, explicit transcript home (2).
    for home in [false, true] {
      let f = try await fixture(bind: false); defer { f.remove() }
      try await f.providers.bindArrivalMetadata(id: f.binding, owners: .init(authority: f.authority,
        capabilities: try Self.capabilities(), select: { input, _, context in
          var substituted = input
          substituted.profileId = nil
          substituted.homeProfileId = nil
          return try await f.owner.select(substituted, context: context)
        }, current: { selected, context in try await f.owner.current(selected, context: context) }))
      var input = f.input
      if home { input.homeProfileId = "explicit-home" } else { input.profileId = "explicit-login" }
      await refuses { try await f.providers.arrivalResolve(input, context: .init()) }
      let counts = await f.probe.counts()
      XCTAssertEqual(counts.commands, 0)
    }
  }

  func testValueInitializerCannotForgeAnOwnerResolution() async throws {
    let f = try await fixture(); defer { f.remove() }
    let forged = Resolved(input: f.input, requirements: .init(programs: [], providers: []))
    await refuses { try await forged.withValue { true } }
    XCTAssertNil(Resolved.current)
  }

  func testResolutionCannotBeUsedByAnotherProviderOwner() async throws {
    let first = try await fixture(), second = try await fixture()
    defer { first.remove(); second.remove() }
    let resolved = try await first.resolve()
    await refuses {
      try await resolved.withValue { try await second.providers.resolve(resolved.input, loginPath: second.root.path) }
    }
    let counts = await second.probe.counts()
    XCTAssertEqual(counts.commands, 0)
  }

  func testOldDetachCannotClearReplacementMetadataOwner() async throws {
    let f = try await fixture(); defer { f.remove() }
    let old = try await f.resolve()
    await f.providers.clearArrivalMetadata(id: f.binding)
    let replacement = UUID()
    try await f.providers.bindArrivalMetadata(id: replacement, owners: .init(authority: f.authority, capabilities: try Self.capabilities(),
      select: { input, _, context in try await f.owner.select(input, context: context) },
      current: { selected, context in try await f.owner.current(selected, context: context) }))
    await f.providers.clearArrivalMetadata(id: f.binding)
    await cancelled { try await old.revalidate() }
    let fresh = try await f.resolve()
    XCTAssertEqual(fresh.input.profileId, "selected-login")
  }

  func testReattachedSamePublicIDCannotReviveOldResolution() async throws {
    let f = try await fixture(); defer { f.remove() }
    let old = try await f.resolve()
    await f.providers.clearArrivalMetadata(id: f.binding)
    try await f.providers.bindArrivalMetadata(id: f.binding, owners: .init(authority: f.authority,
      capabilities: try Self.capabilities(), select: { input, _, context in try await f.owner.select(input, context: context) },
      current: { selected, context in try await f.owner.current(selected, context: context) }))
    await cancelled { try await old.revalidate() }
    let fresh = try await f.resolve()
    XCTAssertEqual(fresh.input.profileId, "selected-login")
  }

  func testDetachDuringSuspendedMetadataReadRejectsLateAnswer() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve(), pause = Pause()
    await f.owner.hold(pause)
    let read = Task { try await resolved.revalidate() }
    await pause.started()
    await f.providers.clearArrivalMetadata(id: f.binding)
    await pause.release()
    await cancelled { try await read.value }
  }

  func testAttachmentStopDuringProbeCannotReturnRunnableProvider() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve(), pause = Pause()
    _ = try f.executable("codex")
    await f.probe.hold(pause)
    let read = Task {
      try await resolved.withValue { try await f.providers.resolve(resolved.input, loginPath: f.root.path) }
    }
    await pause.started()
    f.authority.stop()
    await pause.release()
    await cancelled { try await read.value }
  }

  func testCancellationDuringReadDoesNotLeakTaskLocalResolution() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve(), pause = Pause()
    await f.owner.hold(pause)
    let read = Task { try await resolved.withValue { true } }
    await pause.started()
    read.cancel()
    await pause.release()
    await cancelled { try await read.value }
    XCTAssertNil(Resolved.current)
    XCTAssertThrowsError(try BackendArrivalB5LaunchScope.current())
  }

  func testFinalOwnerCommitChecksAccountAndAttachmentCancellation() async throws {
    // Expanded cases: account invalidation, attachment stop (2).
    for account in [true, false] {
      let f = try await fixture(); defer { f.remove() }
      let resolved = try await f.resolve()
      let provider = try resolved.providerMetadata()
      let launch = BackendAccountLaunch(profile: .init(id: "selected-login", name: "Fixture"),
        environment: ["CODEX_HOME": f.root.appendingPathComponent("profile").path], path: f.root.path)
      if account { f.authority.lifetime.invalidate() } else { f.authority.stop() }
      let persistence = try BackendTaskPersistence(directory: f.root.appendingPathComponent("commit"), ownership: .exclusive)
      XCTAssertThrowsError(try f.authority.withMutation {
        try resolved.requireAccount(launch, provider: provider)
        try persistence.write("launched.json", value: .bool(true))
      })
      XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("commit/launched.json").path))
    }
  }

  func testWrongAccountOrRedirectedHomeIsRefusedAtConsumerComparison() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve(), provider = try resolved.providerMetadata()
    let good = BackendAccountLaunch(profile: .init(id: "selected-login", name: "Fixture"),
      environment: ["CODEX_HOME": f.root.appendingPathComponent("profile").path], path: f.root.path)
    try resolved.requireAccount(good, provider: provider)
    let other = BackendAccountLaunch(profile: .init(id: "wrong-login", name: "Other"), environment: good.environment, path: good.path)
    XCTAssertThrowsError(try resolved.requireAccount(other, provider: provider))
    let redirected = BackendAccountLaunch(profile: good.profile, environment: ["CODEX_HOME": f.root.path], path: good.path)
    XCTAssertThrowsError(try resolved.requireAccount(redirected, provider: provider))
  }

  func testProviderNamesCannotReachBinOrManualInventory() async throws {
    // Expanded cases: three Bin-shaped provider requests (3). They fail before
    // the only owner read doors (select/current); no ManualAccess is available.
    for provider in ["bin", "cloud.arrival.bin", "../Bin"] {
      let f = try await fixture(); defer { f.remove() }
      var input = f.input
      input.provider = provider
      await refuses { try await f.providers.arrivalResolve(input, context: .init()) }
      let counts = await f.owner.counts()
      XCTAssertEqual(counts.selections, 0)
      XCTAssertEqual(counts.reads, 0)
    }
  }

  func testCustomCommandMetadataIsRetainedAndChangeRefuses() async throws {
    let f = try await fixture(provider: "custom:fixture"); defer { f.remove() }
    let file = f.root.appendingPathComponent(BackendCustomAgentsRules.fileName)
    func save(_ command: String) throws {
      let value = NativeRPCValue.object([.init("agents", .array([.object([
        .init("id", .string("custom:fixture")), .init("label", .string("Fixture")), .init("command", .string(command)),
        .init("args", .array([.string("--fixture")])), .init("resumeArgs", .array([.string("resume")]))
      ])]))])
      try value.encodedJSON().write(to: file)
    }
    try save("fixture-agent")
    let resolved = try await f.resolve()
    let metadata = try resolved.providerMetadata()
    XCTAssertEqual(metadata.command, "fixture-agent")
    XCTAssertEqual(metadata.args, ["--fixture"])
    XCTAssertEqual(resolved.requirements.programs, ["custom:fixture", "project-helper"])
    XCTAssertTrue(resolved.requirements.providers.isEmpty)
    try save("different-agent")
    await refuses { try await resolved.revalidate() }
    let counts = await f.probe.counts()
    XCTAssertEqual(counts.commands, 0)
  }

  func testShellMetadataHasOnlyRegisteredHelpersWithoutProfileGuess() async throws {
    let f = try await fixture(provider: "shell", helpers: []); defer { f.remove() }
    let resolved = try await f.resolve()
    XCTAssertEqual(resolved.input.provider, "shell")
    XCTAssertNil(resolved.input.profileId)
    XCTAssertTrue(resolved.requirements.programs.isEmpty)
    XCTAssertTrue(resolved.requirements.providers.isEmpty)
    let probes = await f.probe.counts()
    XCTAssertEqual(probes.commands, 0)
    XCTAssertEqual(probes.paths, 0)
  }

  func testSplitClaudeHomeAddsExactSettingsRequirement() async throws {
    let f = try await fixture(provider: "claude"); defer { f.remove() }
    let home = BackendAccountProfile(id: "transcript-home", name: "Home", provider: "claude",
      configDir: f.root.appendingPathComponent("home-profile").path, system: false, color: "", createdAt: 1)
    try await f.owner.edit { $0.home = home }
    let resolved = try await f.resolve()
    XCTAssertEqual(resolved.input.homeProfileId, home.id)
    XCTAssertEqual(resolved.requirements.providers, [.init(provider: "claude", profileId: "selected-login")])
    XCTAssertEqual(resolved.requirements.settingsProviders,
      [.init(provider: "claude", profileId: "selected-login"), .init(provider: "claude", profileId: home.id)])
  }

  func testDisplayAndUsageChangesDoNotRedirectOrInvalidateSelection() async throws {
    let f = try await fixture(); defer { f.remove() }
    let resolved = try await f.resolve()
    try await f.owner.edit { $0.login?.name = "Renamed"; $0.login?.lastUsedAt = 99; $0.login?.color = "new" }
    try await resolved.revalidate()
    XCTAssertEqual(resolved.input.profileId, "selected-login")
  }

  func testOriginalContextIsPreservedForCurrentGrantRead() async throws {
    let f = try await fixture(); defer { f.remove() }
    let context = BackendLaunchContext(environmentOverrides: ["FIXTURE_SELECTION": "original"], fromAI: true)
    let resolved = try await f.providers.arrivalResolve(f.input, context: context)
    try await resolved.revalidate()
    let seen = await f.owner.seenContext
    XCTAssertEqual(seen, context.environmentOverrides)
  }
}
