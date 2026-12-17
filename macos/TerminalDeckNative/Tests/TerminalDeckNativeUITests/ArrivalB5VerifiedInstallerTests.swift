import Foundation
import CryptoKit
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

final class ArrivalB5VerifiedInstallerTests: XCTestCase, @unchecked Sendable {
  private typealias Installer = BackendAIToolInstaller
  private typealias Programs = BackendArrivalPrograms
  private enum Mutation { case allowed, cancelAccount, cancelAttachment, conflict }
  private struct Values {
    var package = Data("synthetic official binary 1".utf8)
    var downloaded: URL?
    var downloadTamper = false
    var reportedVersion: String? = "1.2.3"
    var mutation = Mutation.allowed
    var rpc: NativeRPCContext?
    var consentRequest: Programs.Request?
    var consent = Programs.Consent.waiting
    var legacyRuns = 0
    var unpackCalls = 0
  }
  private final class State: @unchecked Sendable {
    private let lock = NSLock()
    private var values = Values()
    func read<T>(_ work: (Values) -> T) -> T { lock.withLock { work(values) } }
    func edit(_ work: (inout Values) -> Void) { lock.withLock { work(&values) } }
  }
  private struct NoProcess: BackendAIToolInstallRunning {
    let state: State
    func run(_ argv: [String], environment: [String: String], cwd: String, timeoutMilliseconds: Int,
      line: @escaping @Sendable (String) -> Void) async -> (ok: Bool, output: String) {
      state.edit { $0.legacyRuns += 1 }
      return (false, "Synthetic fixture refuses process execution")
    }
  }
  private struct Fixture: Sendable {
    let root: URL
    let state: State
    let installer: Installer
    let authority: BackendArrivalW4AI.Authority
    let ownership: Installer.ArrivalOwnership
    let adapter: BackendCloudToolsInstallers.Arrival

    static func make() async throws -> Self {
      let root = // Fixture location only: the system temp folder sits behind the /var alias, which Foundation's path
      // standardization rewrites, so no temp path can satisfy the installer's exact-path checks. Use the
      // test bundle's own build folder (no alias); every test removes this root in its defer.
      Bundle(for: ArrivalB5VerifiedInstallerTests.self).bundleURL.deletingLastPathComponent()
        .appendingPathComponent("ArrivalB5-installer-" + UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      let state = State()
      let authority = BackendArrivalW4AI.Authority(subject: UUID().uuidString, deviceId: UUID().uuidString,
        lifetime: CloudArrivalWriteLifetime(), check: {})
      let installer = Installer(dependencies: .init(runner: NoProcess(state: state), loginPath: { "/fixture/bin" },
        installed: { _, _ in (nil, nil) }, resetCaches: {}, publish: { _ in },
        scratch: root.appendingPathComponent("scratch", isDirectory: true), home: root.path, environment: [:]))
      let ownership = Installer.ArrivalOwnership(toolsRoot: root.appendingPathComponent("tools", isDirectory: true), authority: authority,
        disposition: { _ in .required }, authorize: { _, rpc in state.edit { $0.rpc = rpc }; return rpc != nil },
        consent: { request in state.edit { $0.consentRequest = request }; return state.read { $0.consent } },
        withOwnerMutation: { _, work in
          switch state.read({ $0.mutation }) {
          case .allowed: break
          case .cancelAccount: authority.lifetime.invalidate()
          case .cancelAttachment: authority.stop()
          case .conflict: throw CloudFailure.versionChanged
          }
          try work()
        })
      let io = Installer.ArrivalIO(resolve: { manifest, _ in
        guard let address = URL(string: "https://github.com/openai/codex/releases/download/rust-v1.2.3/codex-aarch64-apple-darwin.tar.gz") else {
          throw Installer.ArrivalFailure.unavailable
        }
        let bytes = state.read { $0.package }
        let hash = Self.hash(bytes)
        return .init(package: .init(source: manifest.source, package: manifest.package,
          version: manifest.version ?? "1.2.3", sha256: hash, artifactId: "fixture/" + (manifest.version ?? "unknown") + "/" + hash),
          url: address, bytes: Int64(bytes.count),
          executableName: manifest.toolId, layout: .executable)
      }, download: { _, target in
        var bytes = state.read { $0.package }
        if state.read({ $0.downloadTamper }) { bytes.append(0) }
        try bytes.write(to: target, options: .withoutOverwriting)
        state.edit { $0.downloaded = target }
      }, unpack: { _, package, target in
        state.edit { $0.unpackCalls += 1 }
        try FileManager.default.copyItem(at: package, to: target)
      }, version: { _, _, _ in state.read { $0.reportedVersion } })
      let adapter = await installer.arrival(ownership: ownership, io: io)
      return .init(root: root, state: state, installer: installer, authority: authority, ownership: ownership, adapter: adapter)
    }
    static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    var manifest: Programs.Manifest { .init(toolId: "codex", source: .vendor, package: "codex", version: "1.2.3", executableNames: ["codex"]) }
    func request(manifest: Programs.Manifest? = nil, destination: Programs.Destination? = nil) async throws -> Programs.Request {
      let manifest = manifest ?? self.manifest
      let package = try await adapter.resolveOfficial(manifest, "macos-arm64")
      return .init(operationId: UUID(), manifest: manifest, package: package, platform: "macos-arm64",
        destination: destination ?? .appOwned(ownership.toolsRoot.appendingPathComponent(manifest.toolId, isDirectory: true)))
    }
    func install() async throws -> Programs.Request {
      let request = try await request()
      let artifact = try await adapter.stageVerified(request)
      let answer = try await adapter.codingAI(request, artifact)
      guard answer == .completed else { throw Installer.ArrivalFailure.unavailable }
      return request
    }
    func remove() throws { try FileManager.default.removeItem(at: root) }
  }
  private func fails<T>(_ expected: Installer.ArrivalFailure? = nil, _ work: () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await work(); XCTFail("Expected refusal", file: file, line: line) }
    catch { if let expected { XCTAssertEqual(error as? Installer.ArrivalFailure, expected, file: file, line: line) } }
  }

  private func cancelled<T>(_ work: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await work(); XCTFail("Expected cancellation", file: file, line: line) }
    catch { XCTAssertTrue(error is CancellationError, file: file, line: line) }
  }

  func testExactDestinationAndIndependentPhysicalObservation() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.install()
    let observed = try await fixture.adapter.observe(request)
    XCTAssertEqual(observed?.version, "1.2.3")
    XCTAssertEqual(observed?.packageSHA256, request.package.sha256)
    XCTAssertEqual(observed?.packageVerified, true)
    XCTAssertEqual(observed?.executableVerified, true)
    let executable = try XCTUnwrap(observed?.executable)
    XCTAssertTrue(executable.path.hasPrefix(fixture.ownership.toolsRoot.path + "/codex/.arrival/"))
    XCTAssertEqual(try Data(contentsOf: executable), fixture.state.read { $0.package })
    XCTAssertEqual(fixture.state.read { $0.legacyRuns }, 0)
  }

  func testDestinationMismatchIsRejectedBeforeDownload() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request(destination: .appOwned(fixture.root.appendingPathComponent("elsewhere")))
    await fails(.destination) { try await fixture.adapter.stageVerified(request) }
    XCTAssertNil(fixture.state.read { $0.downloaded })
  }

  func testIndependentlyStagedPackageTamperIsRejected() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    let file = try XCTUnwrap(fixture.state.read { $0.downloaded })
    try Data("modified after staging".utf8).write(to: file)
    await fails(.integrity) { try await fixture.adapter.codingAI(request, artifact) }
    XCTAssertEqual(fixture.state.read { $0.unpackCalls }, 0)
  }

  func testInputEchoDigestDoesNotVerifyDifferentDownloadedBytes() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    fixture.state.edit { $0.downloadTamper = true }
    let request = try await fixture.request()
    await fails(.integrity) { try await fixture.adapter.stageVerified(request) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.ownership.toolsRoot.path))
  }

  func testForgedArtifactReferenceCannotExecute() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let artifact = Programs.Artifact(reference: "b5-stage:foreign", sha256: request.package.sha256)
    await fails(.integrity) { try await fixture.adapter.codingAI(request, artifact) }
    XCTAssertEqual(fixture.state.read { $0.unpackCalls }, 0)
  }

  func testArtifactIsBoundToExactOperation() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let first = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(first)
    let second = try await fixture.request()
    await fails(.integrity) { try await fixture.adapter.codingAI(second, artifact) }
  }

  func testResolvedArtifactIsBoundToManifestAndPlatform() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let changed = Programs.Manifest(toolId: "claude", source: .vendor, package: "codex", version: "1.2.3", executableNames: ["codex"])
    let cases = [
      Programs.Request(operationId: UUID(), manifest: changed, package: request.package, platform: request.platform,
        destination: .appOwned(fixture.ownership.toolsRoot.appendingPathComponent("claude", isDirectory: true))),
      Programs.Request(operationId: UUID(), manifest: request.manifest, package: request.package, platform: "macos-x86_64", destination: request.destination)
    ]
    for value in cases { await fails(.untrustedPackage) { try await fixture.adapter.stageVerified(value) } }
  }

  func testPhysicalVersionIsRequiredAfterSuccessfulUnpack() async throws {
    let versions: [String?] = [nil, "9.9.9"]
    for version in versions {
      let fixture = try await Fixture.make()
      defer { try? fixture.remove() }
      fixture.state.edit { $0.reportedVersion = version }
      let request = try await fixture.request()
      let artifact = try await fixture.adapter.stageVerified(request)
      await fails(.version) { try await fixture.adapter.codingAI(request, artifact) }
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.ownership.toolsRoot.path))
    }
  }

  func testChangedPhysicalExecutableInvalidatesObservation() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.install()
    let value = try await fixture.adapter.observe(request)
    let observation = try XCTUnwrap(value)
    try Data("not the installed executable".utf8).write(to: observation.executable)
    await fails(.integrity) { try await fixture.adapter.observe(request) }
  }

  func testChangedRetainedPackageInvalidatesObservation() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.install()
    let value = try await fixture.adapter.observe(request)
    let observation = try XCTUnwrap(value)
    try Data("not the official package".utf8).write(to: observation.executable.deletingLastPathComponent().appendingPathComponent("package"))
    await fails(.integrity) { try await fixture.adapter.observe(request) }
  }

  func testChangedVersionProbeCannotBeReplacedByInstallerStatus() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.install()
    fixture.state.edit { $0.reportedVersion = "8.8.8" }
    await fails(.version) { try await fixture.adapter.observe(request) }
  }

  func testUnownedExistingExecutableIsPreserved() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let destination = fixture.ownership.toolsRoot.appendingPathComponent("codex", isDirectory: true)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let target = destination.appendingPathComponent("codex")
    let original = Data("existing unowned binary".utf8)
    try original.write(to: target)
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    await fails(.destination) { try await fixture.adapter.codingAI(request, artifact) }
    XCTAssertEqual(try Data(contentsOf: target), original)
  }

  func testOutsideSymlinkIsPreserved() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let destination = fixture.ownership.toolsRoot.appendingPathComponent("codex", isDirectory: true)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let target = destination.appendingPathComponent("codex")
    let outside = fixture.root.appendingPathComponent("untouched")
    try Data("outside bytes".utf8).write(to: outside)
    try FileManager.default.createSymbolicLink(at: target, withDestinationURL: outside)
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    await fails(.destination) { try await fixture.adapter.codingAI(request, artifact) }
    XCTAssertEqual(try Data(contentsOf: outside), Data("outside bytes".utf8))
  }

  func testAttachmentCancellationIsCheckedAtFinalWrite() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    fixture.state.edit { $0.mutation = .cancelAttachment }
    await cancelled { try await fixture.adapter.codingAI(request, artifact) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.ownership.toolsRoot.path))
  }

  func testAccountCancellationIsCheckedAtFinalWrite() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    fixture.state.edit { $0.mutation = .cancelAccount }
    await cancelled { try await fixture.adapter.codingAI(request, artifact) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.ownership.toolsRoot.path))
  }

  func testOwnerCASConflictDoesNotActivate() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    fixture.state.edit { $0.mutation = .conflict }
    await fails { try await fixture.adapter.codingAI(request, artifact) }
    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.ownership.toolsRoot.path))
  }

  func testInterruptedInstallEmitsMatchingCompletionWithoutClaimingReady() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let observation = try await fixture.installer.arrivalObservation(ownership: fixture.ownership)
    let request = try await fixture.request()
    let artifact = try await fixture.adapter.stageVerified(request)
    fixture.state.edit { $0.mutation = .conflict }
    await fails { try await fixture.adapter.codingAI(request, artifact) }
    var iterator = observation.events.makeAsyncIterator()
    let event = await iterator.next()
    if case .installerFinished(let tool, let operation)? = event {
      XCTAssertEqual(tool, request.manifest.toolId)
      XCTAssertEqual(operation, request.operationId)
    } else { XCTFail("Missing actual operation completion event") }
    let installed = try await fixture.adapter.observe(request)
    XCTAssertNil(installed)
    await observation.cancel()
  }

  func testObservationCancellationFinishesItsOwnStream() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let observation = try await fixture.installer.arrivalObservation(ownership: fixture.ownership)
    await observation.cancel()
    var iterator = observation.events.makeAsyncIterator()
    let event = await iterator.next()
    if event != nil { XCTFail("Cancelled observer retained an event source") }
  }

  func testOriginalRPCAndExistingOSConsentCallbackArePreserved() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let request = try await fixture.request()
    let rpc = NativeRPCContext(caller: .internalEngine, ownerID: "synthetic-authorized-caller", requestID: UUID(), capabilities: ["fixture"])
    let allowed = try await fixture.adapter.authorize(request, rpc)
    let consent = try await fixture.adapter.osConsent(request)
    XCTAssertTrue(allowed)
    XCTAssertEqual(fixture.state.read { $0.rpc?.requestID }, rpc.requestID)
    XCTAssertEqual(fixture.state.read { $0.rpc?.ownerID }, rpc.ownerID)
    XCTAssertEqual(fixture.state.read { $0.rpc?.capabilities }, rpc.capabilities)
    XCTAssertEqual(fixture.state.read { $0.consentRequest }, request)
    XCTAssertEqual(consent, .waiting)
  }

  func testLiveResolverRefusesFloatingVersionsAndGlobalPackageRoutesWithoutNetwork() async throws {
    let cases: [(Programs.Source, String?)] = [(.vendor, "latest"), (.npm, "1.2.3"), (.brew, "1.2.3"), (.winget, "1.2.3")]
    for (source, version) in cases {
      let manifest = Programs.Manifest(toolId: "codex", source: source, package: "codex", version: version, executableNames: ["codex"])
      await fails { try await Installer.resolveArrivalOfficial(manifest, platform: "macos-arm64") }
    }
  }

  func testMissingGeminiRuntimeDoesNotFallBackToGlobalLatest() async throws {
    let manifest = Programs.Manifest(toolId: "gemini", source: .vendor, package: "gemini-cli", version: "1.2.3", executableNames: ["gemini"])
    await fails(.unavailable) { try await Installer.resolveArrivalOfficial(manifest, platform: "macos-arm64") }
  }

  func testCodingAIWithHelperDestinationRejectsAnUntrustedArtifactBeforeExecution() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let base = try await fixture.request()
    let request = Programs.Request(operationId: base.operationId, manifest: base.manifest, package: base.package,
      platform: base.platform, destination: .helper)
    await fails(.integrity) { try await fixture.adapter.helper(request, .init(reference: "untrusted", sha256: base.package.sha256)) }
    XCTAssertEqual(fixture.state.read { $0.legacyRuns }, 0)
  }

  func testDestinationParentSymlinkCannotEscape() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let outside = fixture.root.appendingPathComponent("other", isDirectory: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: fixture.ownership.toolsRoot, withDestinationURL: outside)
    let request = try await fixture.request()
    await fails(.destination) { try await fixture.adapter.stageVerified(request) }
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
  }

  func testEarlierPhysicalVersionIsRetainedDuringReplacement() async throws {
    let fixture = try await Fixture.make()
    defer { try? fixture.remove() }
    let first = try await fixture.install()
    let firstValue = try await fixture.adapter.observe(first)
    let firstObservation = try XCTUnwrap(firstValue)
    let firstBytes = try Data(contentsOf: firstObservation.executable)
    fixture.state.edit { $0.package = Data("synthetic official binary 2".utf8); $0.reportedVersion = "1.2.4" }
    let manifest = Programs.Manifest(toolId: "codex", source: .vendor, package: "codex", version: "1.2.4", executableNames: ["codex"])
    let second = try await fixture.request(manifest: manifest)
    let artifact = try await fixture.adapter.stageVerified(second)
    let answer = try await fixture.adapter.codingAI(second, artifact)
    XCTAssertEqual(answer, .completed)
    XCTAssertEqual(try Data(contentsOf: firstObservation.executable), firstBytes)
    let observed = try await fixture.adapter.observe(second)
    XCTAssertEqual(observed?.version, "1.2.4")
  }
}
