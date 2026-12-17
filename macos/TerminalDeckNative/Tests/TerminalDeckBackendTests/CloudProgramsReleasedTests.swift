import Foundation
import CryptoKit
import Testing
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

@Suite("Released required AI programs", .serialized)
struct CloudProgramsReleasedTests {
  static func scratch() throws -> URL {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent(".programs-proof-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }
  actor Reports {
    var values: [NativeRPCValue] = []
    func add(_ value: NativeRPCValue) { values.append(value) }
  }
  static func offline(_ root: URL, discover: @escaping @Sendable () async throws -> [BackendArrivalPrograms.Manifest],
    outside: (@Sendable (BackendArrivalPrograms.Manifest) async -> Bool)? = nil,
    onResolve: @escaping @Sendable () async -> Void = {},
    reports: Reports = Reports()) async throws -> BackendCloudPrograms.Running {
    let installer = BackendAIToolInstaller(dependencies: .init(loginPath: { "/usr/bin:/bin" }, installed: { _, _ in (nil, nil) },
      resetCaches: {}, publish: { await reports.add($0) }, scratch: root.appendingPathComponent("scratch"), home: root.path, environment: [:]))
    let io = BackendAIToolInstaller.ArrivalIO(resolve: { _, _ in
      await onResolve()
      throw BackendAIToolInstaller.ArrivalFailure.unavailable
    }, download: { _, _ in Issue.record("offline owner must not download") },
      unpack: { _, _, _ in Issue.record("offline owner must not unpack") }, version: { _, _, _ in nil })
    return try await BackendCloudPrograms.make(cloudFolder: root.appendingPathComponent("cloud"), subjectHash: String(repeating: "f", count: 64),
      deviceId: UUID().uuidString.lowercased(), installer: installer, toolsRoot: root.appendingPathComponent("tools"),
      lifetime: CloudArrivalWriteLifetime(), serviceTime: { 1_000_000 }, enabled: { true }, discover: discover,
      outside: outside, io: io, every: nil)
  }
  @Test func aProgramThisMacAlreadyRunsIsUsedWithoutASecondCopy() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let manifest = try #require(BackendCloudPrograms.manifest("codex", version: "1.2.3"))
    let running = try await Self.offline(root, discover: { [manifest] }, outside: { $0.toolId == "codex" })
    _ = try await running.owner.cloudRecords()
    await running.owner.waitForCatchUp()
    #expect(await running.owner.status().ready)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("tools/codex").path))
    await running.stop()
  }
  @Test func aProgramThatCannotBeInstalledWaitsInsteadOfRetryingEveryLook() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    actor Count { var value = 0; func add() { value += 1 } }
    let count = Count(), resolves = Count()
    let manifest = try #require(BackendCloudPrograms.manifest("codex", version: "1.2.3"))
    let running = try await Self.offline(root, discover: { await count.add(); return [manifest] },
      onResolve: { await resolves.add() })
    for _ in 0..<3 {
      _ = try await running.owner.cloudRecords()
      await running.owner.waitForCatchUp()
    }
    #expect(await running.owner.status().programs.first?.reason == .unavailable)
    // Discovery (five version runs in the app) happens once per start, not on every look.
    #expect(await count.value == 1)
    // The failed program is asked of the vendor once, then waits (30 seconds, growing), not every look.
    #expect(await resolves.value == 1)
    await running.stop()
  }
  @Test func personOnlyRequirementsAreListedOnceWithoutGuessingOrExecuting() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let reports = Reports()
    let manifest = BackendArrivalPrograms.Manifest(toolId: "store-helper", source: .brew, package: "store-helper", executableNames: ["store-helper"], requiresOSConsent: true)
    let running = try await Self.offline(root, discover: { [manifest] }, reports: reports)
    _ = try await running.owner.cloudRecords()
    await running.owner.waitForCatchUp()
    #expect(await running.owner.status().programs.first?.reason == .osConsent)
    #expect(!(await running.owner.status()).ready)
    _ = try await running.owner.cloudRecords()
    await running.owner.waitForCatchUp()
    #expect(await reports.values.count == 1)
    #expect(await reports.values.first?["state"].string == "needs")
    await running.stop()
  }
  @Test func invalidIncomingIdentityCannotPlaceOrPersistAnotherProgram() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let running = try await Self.offline(root, discover: { [] })
    let manifest = try #require(BackendCloudPrograms.manifest("codex"))
    let value = NativeRPCValue.object([.init("manifest", .string(String(decoding: try JSONEncoder().encode(manifest), as: UTF8.self)))])
    await #expect(throws: CloudFailure.invalidRequest) { try await running.owner.cloudWrite(entity: "program:claude", value: value, expecting: nil) }
    #expect(try await running.owner.cloudRecords().isEmpty)
    await running.stop()
  }
  @Test func anExplicitEmptyInventoryCompletesWithoutInstallingOrStartingAnAI() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let running = try await Self.offline(root, discover: { [] })
    _ = try await running.owner.cloudRecords()
    await running.owner.waitForCatchUp()
    #expect(await running.owner.status().inventoryKnown)
    #expect(await running.owner.status().ready)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("tools").path))
    await running.stop()
  }
  @Test func supportedManifestsUseOnlyOfficialPackagesAndCarryNoLocalPathsOrCredentials() throws {
    for tool in ["claude", "codex", "gemini", "gh", "node"] {
      let manifest = try #require(BackendCloudPrograms.manifest(tool))
      try BackendArrivalPrograms.validate(manifest)
      #expect(manifest.toolId == tool)
      #expect(manifest.executableNames == [tool])
      #expect(manifest.version == nil)
      #expect(!manifest.requiresOSConsent)
      let text = String(decoding: try JSONEncoder().encode(manifest), as: UTF8.self)
      #expect(!text.contains("/Users/") && !text.contains("token") && !text.contains("password"))
    }
    #expect(BackendCloudPrograms.manifest("arbitrary-shell-command") == nil)
  }
  @Test func discoveryPinsActualProviderAndHelperVersions() {
    for probe in ["2.1.7 (Claude Code)", "codex-cli 2.1.7", "gh version 2.1.7 (2026-11-27)", "v2.1.7", "2.1.7"] {
      #expect(BackendCloudPrograms.version(fromProbe: probe) == "2.1.7")
    }
    #expect(BackendCloudPrograms.version(fromProbe: "not installed") == nil)
    #expect(BackendCloudPrograms.manifest("node", version: "2.1.7")?.version == "2.1.7")
  }
  @Test func requiredProgramsPersistAndMissingBinaryIsNeverADelete() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("required.json")
    let first = try BackendCloudPrograms.Required(file: file, enabled: { true })
    let manifest = try #require(BackendCloudPrograms.manifest("codex"))
    try first.write(manifest, expecting: nil)
    let reopened = try BackendCloudPrograms.Required(file: file, enabled: { true })
    #expect(try reopened.read() == ["codex": manifest])
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    // The existing record-owner default is .keep; no binary scan or unlink produces a tombstone.
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("tools/codex/codex").path))
    #expect(try reopened.read()["codex"] == manifest)
  }
  @Test func discoveryCannotOverwriteAPinnedAccountManifest() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = try BackendCloudPrograms.Required(file: root.appendingPathComponent("required.json"), enabled: { true })
    let pinned = BackendArrivalPrograms.Manifest(toolId: "codex", source: .vendor, package: "codex", version: "1.2.3", executableNames: ["codex"])
    try owner.write(pinned, expecting: nil)
    try owner.write(try #require(BackendCloudPrograms.manifest("codex")), expecting: nil, onlyIfMissing: true)
    #expect(try owner.read()["codex"] == pinned)
  }
  @Test func changedRequirementRejectsOldFinalInstallMutation() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = try BackendCloudPrograms.Required(file: root.appendingPathComponent("required.json"), enabled: { true })
    let old = try #require(BackendCloudPrograms.manifest("codex"))
    let new = BackendArrivalPrograms.Manifest(toolId: "codex", source: .vendor, package: "codex", version: "1.2.3", executableNames: ["codex"])
    try owner.write(old, expecting: nil)
    try owner.write(new, expecting: old)
    let request = BackendArrivalPrograms.Request(operationId: UUID(), manifest: old,
      package: .init(source: .vendor, package: "codex", version: "1.2.3", sha256: String(repeating: "a", count: 64), artifactId: "fixture"),
      platform: "macos-arm64", destination: .appOwned(root.appendingPathComponent("tools/codex")))
    #expect(throws: CancellationError.self) { try owner.mutate(request) { Issue.record("stale physical activation") } }
  }
  @Test func aStoppedOwnerAndADeviceWithSettingsOffCannotWriteRequirements() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let off = try BackendCloudPrograms.Required(file: root.appendingPathComponent("off.json"), enabled: { false })
    let stopped = try BackendCloudPrograms.Required(file: root.appendingPathComponent("stopped.json"), enabled: { true })
    stopped.stop()
    let manifest = try #require(BackendCloudPrograms.manifest("claude"))
    #expect(throws: CancellationError.self) { try off.write(manifest, expecting: nil) }
    #expect(throws: CancellationError.self) { try stopped.write(manifest, expecting: nil) }
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("off.json").path))
  }
  @Test func damagedRequiredInventoryIsAnErrorAndNeverACompleteEmptySnapshot() throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("required.json")
    try Data("broken inventory".utf8).write(to: file)
    #expect(throws: (any Error).self) { _ = try BackendCloudPrograms.Required(file: file, enabled: { true }) }
  }
  @Test func appOwnedProviderRunsWhenNothingIsOnTheSystemPATH() async throws {
    let root = try Self.scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    for relative in ["tools/codex/codex"] {
      let file = root.appendingPathComponent(relative)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: file)
    }
    let providers = try BackendNativeProviders(store: NativeStateStore(), dataRoot: root, inheritedEnvironment: [:], home: root.path,
      runner: BackendCommandRunner(), loginPath: { "/usr/bin:/bin" }, binaryProbe: { _, _ in (true, "1.2.3") })
    let binary = await providers.resolveBinary("codex", path: "/usr/bin:/bin")
    #expect(binary.runnable == root.appendingPathComponent("tools/codex/codex").path)
    #expect(binary.usedAlternate)
  }
}

/// Real packages, real hashes/extraction/version probes and the real released sync engine.
/// Only the Cloud service/trusted account are fixture ports; no app, real account or user AI home is opened.
@Suite("Released AI program arrival on a clean second Mac", .serialized)
struct CloudProgramsReleasedEndToEndTests {
  struct OfficialRunner: BackendAIToolInstallRunning {
    let base: any BackendAIToolInstallRunning
    func run(_ argv: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int,
      line: @escaping @Sendable (String) -> Void) async -> (ok: Bool, output: String) {
      let result = await base.run(argv, environment: environment, cwd: cwd, timeoutMilliseconds: timeoutMilliseconds, line: line)
      if !result.ok {
        let command = argv.first == "/usr/bin/sandbox-exec" ? Array(argv.dropFirst(3)) : argv
        print("OFFICIAL CHILD FAILED " + command.prefix(4).joined(separator: " ") + ": " + String(result.output.prefix(1_000)))
      }
      return result
    }
  }
  struct Mac {
    let root: URL
    let key: P256.Signing.PrivateKey
    let id: String
    let engine: CloudSyncEngine
    let programs: BackendCloudPrograms.Running
    let providers: BackendNativeProviders
  }
  static func mac(_ root: URL, id: String, key: P256.Signing.PrivateKey, source: Bool,
    tool: String, others: [(String, P256.Signing.PrivateKey)], service: CloudUpgradeFixtureService) async throws -> Mac {
    let slot = CloudTrustFixtureSlot()
    func entry(_ id: String, _ key: P256.Signing.PrivateKey, how: String) -> BackendCloudTrustedList.Entry {
      let jwk = CloudUpgradeFromShip0220Tests.jwk(key)
      return .init(deviceId: id, signKey: jwk, keyId: BackendCloudDeviceCode.keyId(jwk)!, name: "program proof Mac", trust: "trusted", how: how, trustedAt: 1_000)
    }
    slot.put(try CloudWire.canonical(BackendCloudTrustedList(subject: CloudUpgradeFromShip0220Tests.subject, revision: 1,
      devices: [entry(id, key, how: "self")] + others.map { entry($0.0, $0.1, how: "account") })))
    let trust = BackendCloudTrustStore(subject: CloudUpgradeFromShip0220Tests.subject, slot: slot.port(), pressRefused: { false })
    let cloud = root.appendingPathComponent("cloud", isDirectory: true)
    let store = try CloudSyncStore(root: cloud.appendingPathComponent(CloudUpgradeFromShip0220Tests.subjectHash), subject: CloudUpgradeFromShip0220Tests.subject)
    let engine = try CloudUpgradeFromShip0220Tests.engine(store, service: service, deviceId: id, key: key, trust: trust,
      domains: [BackendCloudPrograms.domain])
    let system = "/usr/bin:/bin:/usr/sbin:/sbin"
    try FileManager.default.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
    let providers = try BackendNativeProviders(store: NativeStateStore(), dataRoot: root, inheritedEnvironment: ["PATH": system, "HOME": root.appendingPathComponent("home").path],
      home: root.appendingPathComponent("home").path, runner: BackendCommandRunner(), loginPath: { system })
    let installer = BackendAIToolInstaller(dependencies: .init(loginPath: { try await providers.loginPath() },
      installed: { tool, refresh in
        let binary = await providers.resolveBinary(tool, path: system, refresh: refresh)
        return (binary.runnable, binary.version)
      }, resetCaches: { await providers.resetCaches() }, publish: { _ in }, scratch: root.appendingPathComponent("install-scratch"),
      home: root.appendingPathComponent("home").path, environment: ["PATH": system, "HOME": root.appendingPathComponent("home").path]))
    // A holds the requirement, not an installer job. Its IO is offline after capture; B alone
    // resolves/downloads official packages. No A executable, local file or upload journal is B's input.
    let io: BackendAIToolInstaller.ArrivalIO
    if source {
      io = .init(resolve: { _, _ in throw BackendAIToolInstaller.ArrivalFailure.unavailable },
        download: { _, _ in throw BackendAIToolInstaller.ArrivalFailure.unavailable },
        unpack: { _, _, _ in throw BackendAIToolInstaller.ArrivalFailure.unavailable }, version: { _, _, _ in nil })
    } else {
      let official = BackendAIToolInstaller.ArrivalIO.official
      io = .init(resolve: { manifest, platform in
        do {
          let package = try await official.resolve(manifest, platform)
          print("OFFICIAL PACKAGE " + manifest.toolId + " version=" + package.package.version + " sha256=" + package.package.sha256 + " bytes=" + String(package.bytes))
          return package
        } catch { print("OFFICIAL RESOLVE FAILED " + manifest.toolId + ": " + String(describing: error))
          throw error }
      }, download: { url, target in
        do { try await official.download(url, target) }
        catch { print("OFFICIAL DOWNLOAD FAILED " + (url.host ?? "unknown") + ": " + String(describing: error))
          throw error }
      }, unpack: { package, source, target in
        do { try await official.unpack(package, source, target) }
        catch { print("OFFICIAL UNPACK FAILED " + package.executableName + ": " + String(describing: error))
          throw error }
      }, version: { file, tool, scratch in
        let version = try await official.version(file, tool, scratch)
        print("OFFICIAL EXECUTABLE PROBE " + tool + " version=" + (version ?? "failed"))
        return version
      }, runner: OfficialRunner(base: official.runner))
    }
    let running = try await BackendCloudPrograms.make(cloudFolder: cloud, subjectHash: CloudUpgradeFromShip0220Tests.subjectHash,
      deviceId: id, installer: installer, toolsRoot: root.appendingPathComponent("tools", isDirectory: true),
      lifetime: CloudArrivalWriteLifetime(), serviceTime: { 1_000_125 }, enabled: { true },
      discover: { source ? [try #require(BackendCloudPrograms.manifest(tool))] : [] }, io: io, every: nil)
    return .init(root: root, key: key, id: id, engine: engine, programs: running, providers: providers)
  }

  struct NoRunner: BackendAIToolInstallRunning {
    func run(_ argv: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int,
      line: @escaping @Sendable (String) -> Void) async -> (ok: Bool, output: String) {
      Issue.record("second start must not run \(argv.first ?? "a program")")
      return (false, "")
    }
  }
  /// The same owner as production after an app restart, with every network and rebuild seam failing the test.
  static func restart(_ root: URL, id: String) async throws -> BackendCloudPrograms.Running {
    let system = "/usr/bin:/bin:/usr/sbin:/sbin"
    let home = root.appendingPathComponent("home").path
    let installer = BackendAIToolInstaller(dependencies: .init(loginPath: { system }, installed: { _, _ in (nil, nil) },
      resetCaches: {}, publish: { _ in }, scratch: root.appendingPathComponent("install-scratch"), home: home,
      environment: ["PATH": system, "HOME": home]))
    let io = BackendAIToolInstaller.ArrivalIO(resolve: { manifest, _ in
      Issue.record("second start must not resolve \(manifest.toolId)")
      throw BackendAIToolInstaller.ArrivalFailure.unavailable
    }, download: { _, _ in Issue.record("second start must not download") },
      unpack: { _, _, _ in Issue.record("second start must not unpack") },
      version: { _, tool, _ in Issue.record("second start must not run \(tool) --version"); return nil },
      metadata: .init(json: { _ in Issue.record("second start must not ask the network"); return .null },
        text: { _ in Issue.record("second start must not ask the network"); return "" },
        download: { _, _ in Issue.record("second start must not download") }),
      runner: NoRunner())
    return try await BackendCloudPrograms.make(cloudFolder: root.appendingPathComponent("cloud", isDirectory: true),
      subjectHash: CloudUpgradeFromShip0220Tests.subjectHash, deviceId: id, installer: installer,
      toolsRoot: root.appendingPathComponent("tools", isDirectory: true), lifetime: CloudArrivalWriteLifetime(),
      serviceTime: { 1_000_250 }, enabled: { true }, discover: { [] }, io: io, every: nil)
  }

  static var selectedPrograms: [String] {
    let all = ["claude", "codex", "gemini", "gh", "node"]
    guard let selected = ProcessInfo.processInfo.environment["TD_PROGRAM_PROOF_ONLY"] else { return all }
    let requested = Set(selected.split(separator: ",").map(String.init))
    return all.filter { requested.contains($0) }
  }
  @Test(arguments: selectedPrograms)
  func aCleanSignedInMacInstallsTheRequiredOfficialProgramWithTheSourceMacOff(tool: String) async throws {
    let root = try CloudProgramsReleasedTests.scratch()
    let idA = UUID().uuidString.lowercased(), idB = UUID().uuidString.lowercased()
    let keyA = P256.Signing.PrivateKey(), keyB = P256.Signing.PrivateKey()
    let service = CloudUpgradeFixtureService(device: idA)
    let a = try await Self.mac(root.appendingPathComponent("Mac-A"), id: idA, key: keyA, source: true, tool: tool, others: [], service: service)
    var b: Mac?
    do {
      try await a.programs.start(outbox: a.engine)
      for _ in 0..<20 where try await a.engine.restoreProgress().queued > 0 { _ = try await a.engine.flush() }
      #expect(await service.segmentCount() > 0)
      await a.programs.stop()
      await a.engine.stop()
      try FileManager.default.removeItem(at: a.root)
      await service.switchDevice(idB)
      let next = try await Self.mac(root.appendingPathComponent("Mac-B"), id: idB, key: keyB, source: false, tool: tool,
        others: [(idA, keyA)], service: service)
      b = next
      #expect(!FileManager.default.fileExists(atPath: next.root.appendingPathComponent("tools/" + tool + "/" + tool).path))
      // Same register -> catch-up pull -> baseline -> owner catch-up as production sign-in.
      try await next.programs.start(outbox: next.engine)
      await next.programs.owner.waitForCatchUp()
      let status = await next.programs.owner.status()
      print("PROGRAM ARRIVAL \(tool): " + status.programs.map { $0.toolId + "=" + $0.state.rawValue + "/" + ($0.reason?.rawValue ?? "verified") }.joined(separator: ","))
      #expect(status.ready)
      let binary = await next.providers.resolveBinary(tool, path: try await next.providers.loginPath(), refresh: true)
      let executable = try #require(binary.runnable)
      #expect(executable == next.root.appendingPathComponent("tools/" + tool + "/" + tool).path)
      #expect(FileManager.default.isExecutableFile(atPath: executable))
      #expect(binary.version?.isEmpty == false)
      #expect(URL(fileURLWithPath: executable).resolvingSymlinksInPath().path.hasPrefix(next.root.appendingPathComponent("tools").path + "/"))
      if tool == "gemini" || tool == "node" {
        let physical = URL(fileURLWithPath: executable).resolvingSymlinksInPath().deletingLastPathComponent()
        #expect(FileManager.default.isExecutableFile(atPath: physical.appendingPathComponent("runtime/bin/node").path))
        if tool == "gemini" {
          #expect(FileManager.default.fileExists(atPath: physical.appendingPathComponent("app/node_modules/@google/gemini-cli/package.json").path))
        }
        let path = try await next.providers.loginPath()
        let nodePath = tool == "node" ? executable : physical.appendingPathComponent("runtime/bin/node").path
        #expect(BackendNativeProviders.lookup("node", path: path) == nodePath)
        #expect(BackendNativeProviders.lookup("npm", path: path) == physical.appendingPathComponent("runtime/bin/npm").path)
        for helper in ["npm", "npx"] {
          let result = try await BackendCommandRunner().run(command: physical.appendingPathComponent("runtime/bin/" + helper).path,
            arguments: ["--version"], environment: ["HOME": next.root.appendingPathComponent("home").path, "PATH": path,
              "npm_config_userconfig": "/dev/null",
              "npm_config_globalconfig": next.root.appendingPathComponent("home/npmrc-global").path],
            cwd: next.root.appendingPathComponent("home").path, timeoutMilliseconds: 10_000)
          #expect(result.succeeded)
          #expect(!result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
          print("PROGRAM HELPER PROOF " + helper + " version=" + result.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
      }
      print("PROGRAM DISK PROOF \(tool): version=" + (binary.version ?? "missing") + " app-owned=true source-Mac-deleted=true")
      await next.programs.stop()
      // Second start with the program installed: confirmed from disk, no network call and no rebuild.
      let again = try await Self.restart(next.root, id: idB)
      _ = try await again.owner.cloudRecords()
      await again.owner.waitForCatchUp()
      let second = await again.owner.status()
      print("PROGRAM SECOND START \(tool): " + second.programs.map { $0.toolId + "=" + $0.state.rawValue }.joined(separator: ","))
      #expect(second.ready)
      #expect(second.programs.map(\.toolId) == [tool])
      await again.stop()
      await next.engine.stop()
      try FileManager.default.removeItem(at: root)
    } catch {
      await a.programs.stop()
      await a.engine.stop()
      if let b {
        await b.programs.stop()
        await b.engine.stop()
      }
      try? FileManager.default.removeItem(at: root)
      throw error
    }
  }
}
