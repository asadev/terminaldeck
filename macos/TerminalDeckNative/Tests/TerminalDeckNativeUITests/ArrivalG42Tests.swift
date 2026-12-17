import Foundation
import CryptoKit
import Darwin
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Written only. Every process/network/helper port uses synthetic material and
/// this suite's scratch paths; the retained installer still owns all real IO.
final class ArrivalG42Tests: XCTestCase, @unchecked Sendable {
  private typealias Installer = BackendAIToolInstaller
  private typealias Programs = BackendArrivalPrograms
  private enum Mutation: Sendable, Equatable { case allowed, account, attachment, original, grant, mark }
  private enum FixtureFailure: Error { case injected }
  private struct Values {
    var calls: [[String]] = []
    var addresses: [String] = []
    var authorize = true
    var disposition = Programs.Disposition.required
    var consent = Programs.Consent.satisfied
    var rpc: NativeRPCContext?
    var finalRPC: NativeRPCContext?
    var mutation = Mutation.allowed
    var tamperDownload: String?
    var badLock = false
    var fakeVersion = false
    var mutateOnProbe = false
    var helperCalls = 0
    var helperBadObservation = false
    var helperLifetime: CloudArrivalWriteLifetime?
    var metadataFailure = false
    var finalWrites = 0
    var gate: DownloadGate?
    var dependencyAlias = false
    var formulaVersion = "1.2.3"
  }
  private final class State: @unchecked Sendable {
    private let lock = NSLock()
    private var values = Values()
    func read<T>(_ body: (Values) -> T) -> T { lock.withLock { body(values) } }
    func edit(_ body: (inout Values) -> Void) { lock.withLock { body(&values) } }
  }
  private actor DownloadGate {
    private var pending: CheckedContinuation<Void, Error>?
    private var entered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func suspend() async throws {
      try Task.checkCancellation()
      try await withCheckedThrowingContinuation { continuation in
        pending = continuation
        entered = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
      }
    }
    func waitForEntry() async {
      if entered { return }
      await withCheckedContinuation { waiters.append($0) }
    }
    func cancel() { pending?.resume(throwing: CancellationError()); pending = nil }
  }
  private struct Material: Sendable {
    let root = Data("synthetic official Gemini archive 1.2.3".utf8)
    let dependency = Data("synthetic official dependency archive 2.0.0".utf8)
    let runtime = Data("synthetic official Node archive 24.1.0".utf8)
    static let rootURL = "https://registry.npmjs.org/@google/gemini-cli/-/gemini-cli-1.2.3.tgz"
    static let dependencyURL = "https://registry.npmjs.org/fixture-dep/-/fixture-dep-2.0.0.tgz"
    static let runtimeURL = "https://nodejs.org/dist/v24.1.0/node-v24.1.0-darwin-arm64.tar.gz"
    static func hash(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }
    static func sri(_ bytes: Data) -> String { "sha512-" + Data(SHA512.hash(data: bytes)).base64EncodedString() }
    func registry(_ name: String, version: String) -> NativeRPCValue {
      let bytes = name == "@google/gemini-cli" ? root : dependency
      let address = name == "@google/gemini-cli" ? Self.rootURL : name == "@github/keytar"
        ? "https://registry.npmjs.org/@github/keytar/-/keytar-2.0.0.tgz" : Self.dependencyURL
      return .object([.init("name", .string(name)), .init("version", .string(version)),
        .init("dist", .object([.init("tarball", .string(address)), .init("integrity", .string(Self.sri(bytes)))])),
        .init("bin", .object([.init("gemini", .string("bundle/gemini.js"))]))])
    }
    func metadata(_ state: State) -> Installer.ArrivalMetadataIO {
      .init(json: { url in
        state.edit { $0.addresses.append(url.absoluteString) }
        if state.read({ $0.metadataFailure }) { throw FixtureFailure.injected }
        if url.host == "nodejs.org" {
          return .array([.object([.init("version", .string("v24.1.0")), .init("lts", .string("Fixture")),
            .init("files", .array([.string("osx-arm64-tar"), .string("osx-x64-tar")]))])])
        }
        if url.host == "formulae.brew.sh" {
          let stable = state.read { $0.formulaVersion }
          return .object([.init("name", .string("gemini-cli")), .init("tap", .string("homebrew/core")),
            .init("disabled", .bool(false)), .init("versions", .object([.init("stable", .string(stable))])),
            .init("dependencies", .array([.string("node")])), .init("patches", .array([])), .init("post_install_defined", .bool(false)),
            .init("urls", .object([.init("stable", .object([.init("url", .string(Self.rootURL.replacingOccurrences(of: "1.2.3", with: stable))),
              .init("checksum", .string(Self.hash(root)))]))]))])
        }
        let registryPath = url.path.removingPercentEncoding ?? url.path
        if registryPath.contains("keytar") { return registry("@github/keytar", version: "2.0.0") }
        if registryPath.contains("fixture-dep") { return registry("fixture-dep", version: "2.0.0") }
        return registry("@google/gemini-cli", version: "1.2.3")
      }, text: { _ in Self.hash(runtime) + "  node-v24.1.0-darwin-arm64.tar.gz\n" + Self.hash(runtime) + "  node-v24.1.0-darwin-x64.tar.gz\n" },
      download: { url, target in
        try Task.checkCancellation()
        if let gate = state.read({ $0.gate }) {
          try await withTaskCancellationHandler { try await gate.suspend() } onCancel: { Task { await gate.cancel() } }
        }
        state.edit { $0.addresses.append(url.absoluteString) }
        var bytes = url.host == "nodejs.org" ? runtime : (url.absoluteString.contains("fixture-dep") || url.absoluteString.contains("keytar")) ? dependency : root
        if state.read({ $0.tamperDownload }) == url.host { bytes.append(0xff) }
        try bytes.write(to: target, options: .withoutOverwriting)
      })
    }
  }

  /// This process port stands for tar/verified Node/npm, not the production
  /// supplier. Its outputs depend on the actual staged archive bytes.
  private struct Runner: BackendAIToolInstallRunning {
    let state: State
    let material: Material
    func run(_ argv: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int,
      line: @escaping @Sendable (String) -> Void) async -> (ok: Bool, output: String) {
      state.edit { $0.calls.append(argv) }
      do {
        try Task.checkCancellation()
        guard argv.count > 3, argv[0] == "/usr/bin/sandbox-exec", environment["npm_config_userconfig"] == "/dev/null",
          environment["npm_config_globalconfig"] == environment["HOME"].map({ $0 + "/npmrc-global" }), environment["HOME"]?.hasPrefix(cwd + "/") == true,
          environment["NODE_OPTIONS"] == nil, environment["NPM_TOKEN"] == nil else { throw FixtureFailure.injected }
        let command = Array(argv.dropFirst(3))
        let tree = URL(fileURLWithPath: cwd, isDirectory: true)
        if command.first == "/usr/bin/tar" {
          guard let index = command.firstIndex(of: "-C"), command.indices.contains(index + 1),
            try Data(contentsOf: tree.appendingPathComponent("material/node.tar.gz")) == material.runtime else { throw FixtureFailure.injected }
          let runtime = URL(fileURLWithPath: command[index + 1], isDirectory: true)
          try write(material.runtime, to: runtime.appendingPathComponent("bin/node"), executable: true)
          try write(Data("npm bundled in official Node".utf8), to: runtime.appendingPathComponent("lib/node_modules/npm/bin/npm-cli.js"))
          return (true, "")
        }
        guard command.first == tree.appendingPathComponent("runtime/bin/node").path else { throw FixtureFailure.injected }
        if command.count == 2, command[1] == "--version" { return (true, "v24.1.0\n") }
        if command.contains("--package-lock-only") {
          let lock = NativeRPCValue.object([.init("lockfileVersion", .number(3)), .init("packages", .object([
            .init("", .object([.init("name", .string("arrival-gemini"))])),
            .init("node_modules/@google/gemini-cli", .object([.init("version", .string(state.read { $0.badLock } ? "9.9.9" : "1.2.3")),
              .init("resolved", .string(Material.rootURL)), .init("integrity", .string(Material.sri(material.root)))])),
            .init("node_modules/" + (state.read { $0.dependencyAlias } ? "fixture-alias" : "fixture-dep"),
              .object([.init("name", .string("fixture-dep")), .init("version", .string("2.0.0")),
              .init("resolved", .string(Material.dependencyURL)), .init("integrity", .string(Material.sri(material.dependency)))])),
            .init("node_modules/@github/keytar", .object([.init("version", .string("2.0.0")),
              .init("resolved", .string("https://registry.npmjs.org/@github/keytar/-/keytar-2.0.0.tgz")),
              .init("integrity", .string(Material.sri(material.dependency)))]))
          ]))])
          try write(lock.encodedJSON(), to: tree.appendingPathComponent("app/package-lock.json"))
          return (true, "")
        }
        if command.contains("ci") {
          let root = tree.appendingPathComponent("app/node_modules/@google/gemini-cli", isDirectory: true)
          let package = try Data(contentsOf: tree.appendingPathComponent("package"))
          let dependency = try Data(contentsOf: tree.appendingPathComponent("material/" + Material.hash(material.dependency) + ".tgz"))
          guard package == material.root, dependency == material.dependency else { throw FixtureFailure.injected }
          try write(package, to: root.appendingPathComponent("bundle/gemini.js"))
          try write(material.registry("@google/gemini-cli", version: "1.2.3").encodedJSON(), to: root.appendingPathComponent("package.json"))
          try write(dependency, to: tree.appendingPathComponent("app/node_modules/" + (state.read { $0.dependencyAlias } ? "fixture-alias" : "fixture-dep") + "/index.js"))
          try write(Data("{}".utf8), to: tree.appendingPathComponent("app/node_modules/@github/keytar/package.json"))
          return (true, "")
        }
        if command.contains("build") {
          let native = tree.appendingPathComponent("app/node_modules/@github/keytar")
          try write(Data("{}".utf8), to: native.appendingPathComponent("binding.gyp"))
          try write(Data(cwd.utf8), to: native.appendingPathComponent("build/config.gypi"))
          try write(material.dependency, to: native.appendingPathComponent("build/Release/keytar.node"))
          return (true, "")
        }
        if command.last == "--version" {
          if state.read({ $0.mutateOnProbe }) {
            try Data("changed after probe".utf8).write(to: tree.appendingPathComponent("app/node_modules/fixture-dep/index.js"))
          }
          return (true, state.read { $0.fakeVersion } ? "9.9.9" : "1.2.3")
        }
        guard command.contains("cache") || command.contains("ls") || command.contains("build") else { throw FixtureFailure.injected }
        return (true, "")
      } catch { return (false, "Synthetic process port refused") }
    }
    private func write(_ data: Data, to file: URL, executable: Bool = false) throws {
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: file, options: .withoutOverwriting)
      if executable, chmod(file.path, 0o700) != 0 { throw FixtureFailure.injected }
    }
  }

  private struct Fixture: Sendable {
    let root: URL
    let state: State
    let installer: Installer
    let ownership: Installer.ArrivalOwnership
    let adapter: BackendCloudToolsInstallers.Arrival
    let material: Material
    let io: Installer.ArrivalIO
    static func make() async throws -> Self {
      let root = Bundle(for: ArrivalG42Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("ArrivalG42-" + UUID().uuidString.lowercased(), isDirectory: true)
        .resolvingSymlinksInPath()
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let state = State(), material = Material()
      let authority = BackendArrivalW4AI.Authority(subject: UUID().uuidString.lowercased(), deviceId: UUID().uuidString.lowercased(),
        lifetime: CloudArrivalWriteLifetime(), check: {})
      let runner = Runner(state: state, material: material)
      let installer = Installer(dependencies: .init(runner: runner, loginPath: { throw FixtureFailure.injected },
        installed: { _, _ in (nil, nil) }, resetCaches: {}, publish: { _ in },
        scratch: root.appendingPathComponent("scratch"), home: root.path, environment: ["NODE_OPTIONS": "untrusted", "NPM_TOKEN": "synthetic"] ))
      let ownership = Installer.ArrivalOwnership(toolsRoot: root.appendingPathComponent("tools", isDirectory: true),
        authority: authority, disposition: { _ in state.read { $0.disposition } },
        authorize: { _, rpc in state.edit { $0.rpc = rpc }; return state.read { $0.authorize } },
        consent: { _ in state.read { $0.consent } }, withOwnerMutation: { _, work in
          switch state.read({ $0.mutation }) {
          case .account: authority.lifetime.invalidate()
          case .attachment: authority.stop()
          case .original: throw CloudFailure.versionChanged
          case .grant: throw NativeRPCError(code: "not-granted", message: "Synthetic revoked grant")
          case .mark: throw Installer.ArrivalFailure.changed
          case .allowed: break
          }
          state.edit { $0.finalRPC = Installer.arrivalInstallRPC }
          try work()
          state.edit { $0.finalWrites += 1 }
        })
      let metadata = material.metadata(state)
      let io = Installer.ArrivalIO(resolve: { manifest, platform in
        if manifest.toolId != "gemini" {
          return .init(package: .init(source: manifest.source, package: manifest.package, version: "1.2.3",
            sha256: Material.hash(material.root), artifactId: "fixture-helper"), url: try ArrivalG42Tests.url(Material.rootURL),
            bytes: Int64(material.root.count), executableName: "fixture-helper", layout: .executable)
        }
        return try await Installer.resolveArrivalNodePackage(manifest, platform: platform, metadata: metadata)
      }, download: metadata.download, unpack: { _, _, _ in throw FixtureFailure.injected }, version: { _, _, _ in nil },
      metadata: metadata, runner: runner, helper: { request, artifact, rpc, lifetime in
        state.edit { $0.helperCalls += 1; $0.helperLifetime = lifetime; $0.rpc = rpc }
        let file = root.appendingPathComponent("helper/fixture-helper")
        if state.read({ $0.mutation }) == .account { authority.lifetime.invalidate() }
        if state.read({ $0.mutation }) == .attachment { authority.stop() }
        try authority.withMutation {
          try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
          try material.root.write(to: file)
          guard chmod(file.path, 0o700) == 0 else { throw FixtureFailure.injected }
        }
        return .init(version: "1.2.3", packageSHA256: artifact.sha256, executableName: request.manifest.toolId,
          executable: file, packageVerified: true, executableVerified: !state.read { $0.helperBadObservation })
      })
      let adapter = await installer.arrival(ownership: ownership, io: io)
      return .init(root: root, state: state, installer: installer, ownership: ownership, adapter: adapter, material: material, io: io)
    }
    var rpc: NativeRPCContext { .init(caller: .page, ownerID: "synthetic-seat", capabilities: ["ai-tools:install"]) }
    func manifest(source: Programs.Source = .vendor, version: String? = "1.2.3") -> Programs.Manifest {
      .init(toolId: "gemini", source: source, package: source == .brew ? "gemini-cli" : "@google/gemini-cli",
        version: version, executableNames: ["gemini"])
    }
    func request(_ manifest: Programs.Manifest? = nil) async throws -> Programs.Request {
      let manifest = manifest ?? self.manifest()
      let package = try await adapter.resolveOfficial(manifest, "macos-arm64")
      return .init(operationId: UUID(), manifest: manifest, package: package, platform: "macos-arm64",
        destination: .appOwned(ownership.toolsRoot.appendingPathComponent(manifest.toolId, isDirectory: true)))
    }
    func install(_ manifest: Programs.Manifest? = nil) async throws -> (Programs.Request, Programs.Observation) {
      let request = try await request(manifest)
      let artifact = try await adapter.stageVerified(request)
      let observed = try await installer.arrivalInstall(request, artifact: artifact, rpc: rpc)
      return (request, observed)
    }
    var active: URL { ownership.toolsRoot.appendingPathComponent("gemini/gemini") }
    func remove() throws { try FileManager.default.removeItem(at: root) }
  }
  private static func url(_ text: String) throws -> URL {
    guard let value = URL(string: text) else { throw FixtureFailure.injected }
    return value
  }
  private func refuses<T>(_ expected: Installer.ArrivalFailure? = nil, _ work: () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await work(); XCTFail("Expected refusal", file: file, line: line) }
    catch { if let expected { XCTAssertEqual(error as? Installer.ArrivalFailure, expected, file: file, line: line) } }
  }

  func testExactGeminiRuntimeAndDependenciesUseOnlyDeclaredDestination() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let (request, observed) = try await fixture.install()
    XCTAssertEqual(observed.version, "1.2.3")
    XCTAssertEqual(observed.packageSHA256, Material.hash(fixture.material.root))
    XCTAssertTrue(observed.packageVerified && observed.executableVerified)
    XCTAssertTrue(observed.executable.path.hasPrefix(fixture.ownership.toolsRoot.path + "/gemini/.arrival/"))
    let root = observed.executable.deletingLastPathComponent()
    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("runtime/bin/node")), fixture.material.runtime)
    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("app/node_modules/fixture-dep/index.js")), fixture.material.dependency)
    let reopened = try await fixture.adapter.observe(request)
    XCTAssertEqual(reopened, observed)
  }

  func testVendorNpmAndBrewSourcesCompleteThroughSamePhysicalOwner() async throws {
    for source in [Programs.Source.vendor, .npm, .brew] {
      let fixture = try await Fixture.make()
      defer { try? fixture.remove() }
      let (request, observed) = try await fixture.install(fixture.manifest(source: source))
      XCTAssertEqual(request.package.source, source)
      XCTAssertTrue(observed.executableVerified)
      XCTAssertEqual(fixture.state.read { $0.finalWrites }, 1)
      XCTAssertTrue(fixture.state.read { $0.calls.allSatisfy { !$0.contains("-g") && !$0.contains("brew") && !$0.contains(where: { $0.contains("@latest") }) } })
    }
  }

  func testUnversionedOfficialResolutionIsPinnedOnceForThisAttachment() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let manifest = fixture.manifest(version: nil)
    let first = try await fixture.request(manifest)
    let second = try await fixture.request(manifest)
    XCTAssertEqual(first.package, second.package)
    XCTAssertEqual(first.package.version, "1.2.3")
    XCTAssertEqual(fixture.state.read { $0.addresses.filter { $0.hasSuffix("/latest") }.count }, 1)
    let artifact = try await fixture.adapter.stageVerified(first)
    let result = try await fixture.installer.arrivalInstall(first, artifact: artifact, rpc: fixture.rpc)
    XCTAssertEqual(result.version, "1.2.3")
    XCTAssertEqual(fixture.state.read { $0.addresses.filter { $0.hasSuffix("/latest") }.count }, 1)
  }

  func testTamperedRootArchiveCannotBeVerifiedByEchoedDigest() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    fixture.state.edit { $0.tamperDownload = "registry.npmjs.org" }
    await refuses(.integrity) { try await fixture.adapter.stageVerified(request) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.active.path))
  }

  func testTamperedNodeArchiveRefusesBeforeAnyRuntimeExecution() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    fixture.state.edit { $0.tamperDownload = "nodejs.org" }
    await refuses(.integrity) { try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: fixture.rpc) }
    XCTAssertTrue(fixture.state.read { $0.calls.isEmpty })
  }

  func testDependencyArchiveSRIIsIndependentOfSuccessfulNpmExit() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    fixture.state.edit { $0.tamperDownload = "registry.npmjs.org" }
    await refuses(.integrity) { try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: fixture.rpc) }
    XCTAssertFalse(fixture.state.read { $0.calls.contains { $0.contains("ci") } })
  }

  func testPhysicalDependencyTamperRefusesFreshObservation() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let (request, observed) = try await fixture.install()
    let file = observed.executable.deletingLastPathComponent().appendingPathComponent("app/node_modules/fixture-dep/index.js")
    try Data("tampered dependency".utf8).write(to: file)
    await refuses(.integrity) { try await fixture.adapter.observe(request) }
  }

  func testExecutableThatOnlyEchoesVersionCannotReplaceInstalledBytes() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let (request, observed) = try await fixture.install()
    try Data("#!/bin/sh\necho 1.2.3\n".utf8).write(to: observed.executable)
    await refuses(.integrity) { try await fixture.adapter.observe(request) }
  }

  func testWrongRuntimeOrPackageVersionCannotActivate() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    fixture.state.edit { $0.fakeVersion = true }
    await refuses(.version) { try await fixture.install() }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.active.path))
  }

  func testLockWithDifferentExactRootIsRejectedBeforeDependencyScripts() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    fixture.state.edit { $0.badLock = true }
    await refuses(.integrity) { try await fixture.install() }
    XCTAssertFalse(fixture.state.read { $0.calls.contains { $0.contains("ci") } })
  }

  func testMutationDuringPhysicalProbeDoesNotBecomeVerifiedReceipt() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    fixture.state.edit { $0.mutateOnProbe = true }
    await refuses(.changed) { try await fixture.install() }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.active.path))
  }

  func testOriginalRPCReachesAuthorizationAndFinalOwnerWithoutReplacement() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    let rpc = fixture.rpc
    _ = try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: rpc)
    XCTAssertEqual(fixture.state.read { $0.rpc?.requestID }, rpc.requestID)
    XCTAssertEqual(fixture.state.read { $0.finalRPC?.requestID }, rpc.requestID)
    XCTAssertEqual(fixture.state.read { $0.finalRPC?.ownerID }, rpc.ownerID)
  }

  func testDeniedConsentOwnerCannotBecomeACompletedHelperInstall() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    fixture.state.edit { $0.consent = .waiting }
    let request = try await helperRequest(fixture)
    let artifact = try await fixture.adapter.stageVerified(request)
    await refuses(.osConsent) { try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: fixture.rpc) }
    XCTAssertEqual(fixture.state.read { $0.helperCalls }, 0)
  }

  func testHelperCompletionReceivesOriginalRPCAndAccountLifetime() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await helperRequest(fixture)
    let artifact = try await fixture.adapter.stageVerified(request)
    let rpc = fixture.rpc
    let result = try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: rpc)
    XCTAssertTrue(result.packageVerified && result.executableVerified)
    XCTAssertEqual(fixture.state.read { $0.helperCalls }, 1)
    XCTAssertEqual(fixture.state.read { $0.rpc?.requestID }, rpc.requestID)
    XCTAssertTrue(fixture.state.read { $0.helperLifetime === fixture.ownership.authority.lifetime })
  }

  func testHelperAcknowledgementWithoutIndependentObservationIsRejected() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    fixture.state.edit { $0.helperBadObservation = true }
    let request = try await helperRequest(fixture)
    let artifact = try await fixture.adapter.stageVerified(request)
    await refuses(.integrity) { try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: fixture.rpc) }
  }

  private func helperRequest(_ fixture: Fixture) async throws -> Programs.Request {
    let manifest = Programs.Manifest(toolId: "fixture-helper", source: .vendor, package: "fixture-helper", version: "1.2.3",
      executableNames: ["fixture-helper"], requiresOSConsent: true)
    let package = try await fixture.adapter.resolveOfficial(manifest, "macos-arm64")
    return .init(operationId: UUID(), manifest: manifest, package: package, platform: "macos-arm64", destination: .helper)
  }

  func testAccountAndAttachmentCancellationAreCheckedInsideFinalCommit() async throws {
    for mutation in [Mutation.account, .attachment] {
      let fixture = try await Fixture.make()
      defer { try? fixture.remove() }
      fixture.state.edit { $0.mutation = mutation }
      do { _ = try await fixture.install(); XCTFail("Expected cancellation") }
      catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.active.path))
      XCTAssertEqual(fixture.state.read { $0.finalWrites }, 0)
    }
  }

  func testWrongOriginalRevokedGrantAndLocalMarkRemainOwnerRefusals() async throws {
    for mutation in [Mutation.original, .grant, .mark] {
      let fixture = try await Fixture.make()
      defer { try? fixture.remove() }
      fixture.state.edit { $0.mutation = mutation }
      await refuses { try await fixture.install() }
      XCTAssertEqual(fixture.state.read { $0.finalWrites }, 0)
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.active.path))
    }
  }

  func testOffAndNotOnThisDeviceNeverReachRuntimeOrFinalWriter() async throws {
    for disposition in [Programs.Disposition.syncOff, .notOnThisDevice] {
      let fixture = try await Fixture.make()
      defer { try? fixture.remove() }
      fixture.state.edit { $0.disposition = disposition }
      await refuses(.changed) { try await fixture.install() }
      XCTAssertTrue(fixture.state.read { $0.calls.isEmpty })
      XCTAssertEqual(fixture.state.read { $0.finalWrites }, 0)
    }
  }

  func testDeniedOriginalAuthorizationCannotExecuteAnyPackage() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    fixture.state.edit { $0.authorize = false }
    await refuses(.approval) { try await fixture.install() }
    XCTAssertTrue(fixture.state.read { $0.calls.isEmpty })
  }

  func testForeignOperationCannotBorrowVerifiedArtifact() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let first = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(first)
    let other = try await fixture.request()
    await refuses(.integrity) { try await fixture.installer.arrivalInstall(other, artifact: artifact, rpc: fixture.rpc) }
    XCTAssertTrue(fixture.state.read { $0.calls.isEmpty })
  }

  func testForeignAccountCannotBorrowAnotherInstallersArtifactReference() async throws {
    let first = try await Fixture.make(), second = try await Fixture.make()
    defer { try? first.remove(); try? second.remove() }
    let request = try await first.request()
    let artifact = try await first.adapter.stageVerified(request)
    await refuses(.integrity) { try await second.installer.arrivalInstall(request, artifact: artifact, rpc: second.rpc) }
    XCTAssertTrue(second.state.read { $0.calls.isEmpty })
  }

  func testForgedReceiptCannotOverrideIndependentRebuild() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let (request, observed) = try await fixture.install()
    let root = observed.executable.deletingLastPathComponent()
    let receiptFile = root.appendingPathComponent("receipt.json")
    let receipt = try NativeRPCValue.parseJSON(Data(contentsOf: receiptFile))
    let fake = Data("fake executable 1.2.3".utf8)
    try fake.write(to: observed.executable)
    try receipt.setting("executableSHA256", .string(Material.hash(fake))).encodedJSON().write(to: receiptFile)
    await refuses(.integrity) { try await fixture.adapter.observe(request) }
  }

  func testDestinationOutsideRetainedToolsRootRefusesBeforeDownload() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let first = try await fixture.request()
    let request = Programs.Request(operationId: first.operationId, manifest: first.manifest, package: first.package,
      platform: first.platform, destination: .appOwned(fixture.root.appendingPathComponent("outside")))
    let before = fixture.state.read { $0.addresses.count }
    await refuses(.destination) { try await fixture.adapter.stageVerified(request) }
    XCTAssertEqual(fixture.state.read { $0.addresses.count }, before)
  }

  func testUnownedExecutableIsPreservedOnRefusal() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    try FileManager.default.createDirectory(at: fixture.active.deletingLastPathComponent(), withIntermediateDirectories: true)
    let original = Data("unowned program".utf8)
    try original.write(to: fixture.active)
    await refuses(.destination) { try await fixture.install() }
    XCTAssertEqual(try Data(contentsOf: fixture.active), original)
  }

  func testFailedOfficialInventoryIsNotACompleteEmptyProgramSet() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    fixture.state.edit { $0.metadataFailure = true }
    await refuses { try await fixture.request() }
    let ports = BackendCloudToolsInstallers.arrival(fixture.adapter)
    let programs = try Programs(platform: "macos-arm64", appToolsRoot: fixture.ownership.toolsRoot, ports: ports)
    try await programs.begin(generation: "fixture", manifests: nil)
    let unknown = await programs.status()
    XCTAssertFalse(unknown.inventoryKnown)
    XCTAssertFalse(unknown.ready)
    try await programs.begin(generation: "fixture", manifests: [])
    let zero = await programs.status()
    XCTAssertTrue(zero.inventoryKnown)
    XCTAssertTrue(zero.ready)
  }

  func testObservationCancellationDrainsOnlyItsStagingAndClosesItsStream() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let observation = try await fixture.installer.arrivalObservation(ownership: fixture.ownership)
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    await observation.cancel()
    var iterator = observation.events.makeAsyncIterator()
    let end = await iterator.next()
    XCTAssertNil(end)
    await refuses { try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: fixture.rpc) }
    let scratch = fixture.root.appendingPathComponent("scratch")
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
  }

  func testOldObservationStopDoesNotDetachNewAccountGraph() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let observation = try await fixture.installer.arrivalObservation(ownership: fixture.ownership)
    let authority = BackendArrivalW4AI.Authority(subject: UUID().uuidString.lowercased(), deviceId: UUID().uuidString.lowercased(),
      lifetime: CloudArrivalWriteLifetime(), check: {})
    let ownership = Installer.ArrivalOwnership(toolsRoot: fixture.root.appendingPathComponent("new-tools", isDirectory: true),
      authority: authority, disposition: { _ in .required }, authorize: { _, _ in true }, consent: { _ in .satisfied },
      withOwnerMutation: { _, work in try work() })
    let current = await fixture.installer.arrival(ownership: ownership, io: fixture.io)
    let manifest = fixture.manifest()
    let package = try await current.resolveOfficial(manifest, "macos-arm64")
    let request = Programs.Request(operationId: UUID(), manifest: manifest, package: package, platform: "macos-arm64",
      destination: .appOwned(ownership.toolsRoot.appendingPathComponent("gemini", isDirectory: true)))
    let artifact = try await current.stageVerified(request)
    await observation.cancel()
    let result = try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: fixture.rpc)
    XCTAssertTrue(result.executableVerified)
    XCTAssertTrue(authority.lifetime.isActive)
  }

  func testSuccessfulInstallConsumesStageAndCannotReplayIt() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    _ = try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: fixture.rpc)
    await refuses(.integrity) { try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: fixture.rpc) }
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.root.appendingPathComponent("scratch").path).isEmpty)
  }

  func testCancelledAccountHasNoNewResolverOrProcessActivity() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    fixture.ownership.authority.lifetime.invalidate()
    await refuses { try await fixture.request() }
    XCTAssertTrue(fixture.state.read { $0.addresses.isEmpty && $0.calls.isEmpty })
  }

  func testLegacyStatusReadsDoNotActivateArrivalOrCreateTools() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let statuses = await fixture.installer.all()
    XCTAssertEqual(statuses.count, 3)
    XCTAssertTrue(fixture.state.read { $0.addresses.isEmpty && $0.calls.isEmpty })
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.ownership.toolsRoot.path))
  }

  func testAbsentArrivalBindingRejectsBeforeAnyIO() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let artifact = Programs.Artifact(reference: "absent-stage", sha256: request.package.sha256)
    await refuses(.integrity) { try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: fixture.rpc) }
    XCTAssertTrue(fixture.state.read { $0.calls.isEmpty })
  }

  func testNoInstallerToolOrObservationCanEnumerateBin() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let (_, result) = try await fixture.install()
    XCTAssertEqual(result.executableName, "gemini")
    let state = fixture.state
    let gate = BackendArrivalW8Delete(deviceId: UUID().uuidString.lowercased(), lifetime: fixture.ownership.authority.lifetime,
      ports: .init(check: {}, syncEnabled: { _ in true }, mark: { _, _ in nil }, target: { _ in nil },
        owners: { state.edit { $0.helperCalls += 1 }; throw FixtureFailure.injected },
        manuals: { state.edit { $0.helperCalls += 1 }; throw FixtureFailure.injected },
        history: { _, _ in state.edit { $0.helperCalls += 1 }; throw FixtureFailure.injected },
        publish: { _, _ in throw FixtureFailure.injected }, sourceChanged: { _ in }, macName: { $0 }))
    do { _ = try await gate.contents(allowBin: false); XCTFail("AI must not receive Bin contents") }
    catch { XCTAssertEqual(error as? BackendArrivalW8Delete.Failure, .manualOnly) }
    do { _ = try await gate.open("program-original", version: nil, allowBin: false); XCTFail("AI must not open Bin material") }
    catch { XCTAssertEqual(error as? BackendArrivalW8Delete.Failure, .manualOnly) }
    XCTAssertEqual(state.read { $0.helperCalls }, 0)
  }

  func testWrongReceiptFieldsCannotDeclareAProgramReady() async throws {
    for field in ["tool", "version", "platform", "packageSHA256"] {
      let fixture = try await Fixture.make()
      defer { try? fixture.remove() }
      let (request, observation) = try await fixture.install()
      let file = observation.executable.deletingLastPathComponent().appendingPathComponent("receipt.json")
      let bytes = try NativeRPCValue.parseJSON(Data(contentsOf: file))
      try bytes.setting(field, .string("foreign-receipt")).encodedJSON().write(to: file)
      await refuses(.integrity) { try await fixture.adapter.observe(request) }
    }
  }

  func testHelperFinalOwnerHonorsBothCancellationFences() async throws {
    for mutation in [Mutation.account, .attachment] {
      let fixture = try await Fixture.make()
      defer { try? fixture.remove() }
      let request = try await helperRequest(fixture)
      let artifact = try await fixture.adapter.stageVerified(request)
      fixture.state.edit { $0.mutation = mutation }
      do { _ = try await fixture.installer.arrivalInstall(request, artifact: artifact, rpc: fixture.rpc); XCTFail("Expected cancelled helper") }
      catch { XCTAssertTrue(error is CancellationError) }
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("helper/fixture-helper").path))
    }
  }
  func testStopCancelsAndDrainsAnInFlightPrivateDownload() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let observation = try await fixture.installer.arrivalObservation(ownership: fixture.ownership)
    let request = try await fixture.request()
    let gate = DownloadGate()
    fixture.state.edit { $0.gate = gate }
    let stage = Task { try await fixture.adapter.stageVerified(request) }
    await gate.waitForEntry()
    await observation.cancel()
    do { _ = try await stage.value; XCTFail("A drained stage cannot complete") }
    catch { XCTAssertTrue(error is CancellationError) }
    XCTAssertEqual(fixture.state.read { $0.finalWrites }, 0)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.root.appendingPathComponent("scratch").path).isEmpty)
  }

  func testCoordinatorPortKeepsOriginalApprovalAndFreshReadyObservation() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let programs = try Programs(platform: "macos-arm64", appToolsRoot: fixture.ownership.toolsRoot,
      ports: BackendCloudToolsInstallers.arrival(fixture.adapter))
    let manifest = fixture.manifest()
    try await programs.begin(generation: "accepted-catalog", manifests: [manifest])
    let rpc = fixture.rpc
    let status = try await programs.install(toolId: "gemini", expectedManifest: manifest, context: rpc)
    XCTAssertEqual(status.state, .ready)
    let snapshot = await programs.status()
    XCTAssertTrue(snapshot.requiredSetComplete)
    XCTAssertEqual(fixture.state.read { $0.finalRPC?.requestID }, rpc.requestID)
    XCTAssertEqual(fixture.state.read { $0.finalWrites }, 1)
  }

  private struct AccountAuth: CloudAuthenticationPort {
    let subject: String
    let device: String
    func credentials() async throws -> CloudAuthSession {
      .init(accessToken: "synthetic", refreshToken: "synthetic", expiresAt: 10000,
        user: .init(id: subject, displayName: "Fixture"), capabilities: .closed)
    }
    func deviceRegistration() async throws -> CloudDeviceRegistration {
      let publicKey = CloudPublicJWK(kty: "EC", crv: "P-256", x: "synthetic", y: "synthetic")
      return .init(deviceId: device, label: "Fixture", platform: .macos, appVersion: "fixture",
        signPublicJwk: publicKey, wrapPublicJwk: publicKey)
    }
    func signRequest(method: String, pathAndQuery: String, body: Data, timestamp: Int64, requestId: String) async throws -> CloudRequestProof {
      .init(deviceId: device, time: timestamp, requestId: requestId, signature: "synthetic")
    }
  }
  private struct CapabilityHTTP: ArrivalHTTPPort {
    let mode: String
    func send(_ request: URLRequest, maximumResponseBytes: Int) async throws -> ArrivalHTTPResponse {
      guard request.url?.host == "g42.test", request.url?.path == "/v1/arrival/capabilities",
        let requestID = request.value(forHTTPHeaderField: "X-TD-Request") else { throw FixtureFailure.injected }
      if mode == "legacy" { return .init(status: 404, body: Data()) }
      let answer = ArrivalCapabilities(requestId: requestID, protocolName: CloudArrivalWire.protocolName,
        enabled: mode != "off", storageEntitled: mode != "free",
        formats: [CloudArrivalWire.bundleFormat, CloudArrivalWire.indexFormat], maxPartBytes: try .init(1024),
        maxParts: 10000, transfersPerDevice: 8, transfersPerAccount: 32, openUploadsPerDevice: 16,
        controlBodyBytes: 4194304, storageLimitBytes: try .init(1000000), storedBytes: .zero, reservedBytes: .zero,
        unlock: .init(mode: "account", epoch: 1, brainEpoch: 1, escrowReady: false))
      return .init(status: 200, body: try CloudArrivalWire.encode(answer))
    }
  }
  func testOffLegacyFreeAndClientDisabledNeverConstructInstallOwnerWork() async throws {
    for mode in ["off", "legacy", "free", "client-disabled"] {
      let fixture = try await Fixture.make()
      defer { try? fixture.remove() }
      let subject = UUID().uuidString.lowercased(), device = UUID().uuidString.lowercased()
      let endpoint = try CloudSyncEndpoint(base: Self.url("https://g42.test/v1"), environment: .test, objectHosts: ["objects.g42.test"])
      let transport = try CloudArrivalTransport(endpoint: endpoint, subject: .init(issuer: "https://issuer.g42.test", sub: subject),
        auth: AccountAuth(subject: subject, device: device), http: CapabilityHTTP(mode: mode),
        discoverFromService: mode != "client-disabled", clock: { 1000 })
      let composition = BackendArrivalComposition(transport: transport, current: { true }, makeEngine: { _, _ in
        _ = try await fixture.request()
        throw FixtureFailure.injected
      })
      let state = try await composition.discover()
      XCTAssertEqual(state, .legacy)
      XCTAssertTrue(fixture.state.read { $0.addresses.isEmpty && $0.calls.isEmpty })
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.ownership.toolsRoot.path))
      await composition.stop()
    }
  }

  func testInterruptedPrivatePreparationIsNotAReadyInstallation() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let destination = fixture.active.deletingLastPathComponent()
    let incomplete = destination.appendingPathComponent(".arrival/stage-interrupted/runtime")
    try FileManager.default.createDirectory(at: incomplete, withIntermediateDirectories: true)
    try Data("partial output before a crash".utf8).write(to: incomplete.appendingPathComponent("node"))
    let request = try await fixture.request()
    let found = try await fixture.adapter.observe(request)
    XCTAssertNil(found)
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.active.path))
    XCTAssertTrue(fixture.state.read { $0.calls.isEmpty })
  }

  func testPreparedVerifiedTreeCanCompletePointerReplayWithoutReplacingItsBytes() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let (_, original) = try await fixture.install()
    let retained = try Installer.arrivalDigest(original.executable)
    // This scratch fixture represents loss between durable tree publication and
    // activation. A real hand-delete reaches the retained owner's local mark.
    try FileManager.default.removeItem(at: fixture.active)
    let (_, replayed) = try await fixture.install()
    XCTAssertEqual(replayed.executable, original.executable)
    XCTAssertEqual(try Installer.arrivalDigest(replayed.executable).sha256, retained.sha256)
    XCTAssertTrue(replayed.packageVerified && replayed.executableVerified)
  }

  func testNpmAliasVerifiesActualRegistryIdentityAndKeepsItsDeclaredInstallPath() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    fixture.state.edit { $0.dependencyAlias = true }
    let (_, observed) = try await fixture.install(fixture.manifest(source: .npm))
    let dependency = observed.executable.deletingLastPathComponent().appendingPathComponent("app/node_modules/fixture-alias/index.js")
    XCTAssertEqual(try Data(contentsOf: dependency), fixture.material.dependency)
    XCTAssertFalse(fixture.state.read { $0.addresses.contains { $0.contains("/fixture-alias/") } })
  }

  func testPinnedBrewManifestKeepsItsExactVersionAfterStableChanges() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    fixture.state.edit { $0.formulaVersion = "9.9.9" }
    let (request, observed) = try await fixture.install(fixture.manifest(source: .brew))
    XCTAssertEqual(request.package.version, "1.2.3")
    XCTAssertEqual(observed.version, "1.2.3")
    XCTAssertFalse(fixture.state.read { $0.addresses.contains { $0.contains("gemini-cli-9.9.9.tgz") } })
  }

}
