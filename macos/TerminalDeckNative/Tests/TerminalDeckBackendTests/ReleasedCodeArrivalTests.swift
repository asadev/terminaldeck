import CryptoKit
import Foundation
import SQLite3
import Synchronization
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

private actor CodeArrivalFetchMeter {
  private var active = 0
  private var peak = 0
  private var calls: [String: Int] = [:]
  func fetch(_ reference: CloudBlobRef, source: String, engine: CloudSyncEngine) async throws -> CloudLocalBlob {
    active += 1; peak = max(peak, active); calls[reference.blobId, default: 0] += 1
    defer { active -= 1 }
    // Real elapsed latency, rather than advancing a fixture clock.
    try await Task.sleep(for: .milliseconds(40))
    return try await engine.sealedFile(reference, sourceId: source)
  }
  func result() -> (peak: Int, calls: [String: Int]) { (peak, calls) }
}

/// Two isolated Macs use the real account return, signed/encrypted released SYNC,
/// sealed backup engine, nested-object downloads and get-code disk publisher.
/// The saved-password key is fixture custody: account-key recovery is another job.
final class ReleasedCodeArrivalTests: XCTestCase, @unchecked Sendable {
  final class Choice: @unchecked Sendable {
    private let lock = NSLock()
    private var value = true
    func withLock<T>(_ action: (inout Bool) -> T) -> T { lock.withLock { action(&value) } }
  }
  static let fixtureRoot = CloudBrainMemoryFixture.approvedRoot.appendingPathComponent("code-arrival", isDirectory: true)
  struct Pair {
    let root: URL
    let a: Mac
    let b: Mac
    let service: CloudUpgradeFixtureService
  }
  struct Mac: Sendable {
    let fixture: CloudAccountFixture
    let device: CloudDeviceRegistration
    let engine: CloudSyncEngine
    let code: BackendCloudCodeBackup
    let account: BackendCloudAccount
    let registry: BackendPROJRegistry
    let folders: BackendProjectFolders
    let roots: BackendCloudProjectFolderRoots
    let secrets: CloudSecretsFixtureLocal
    let data: URL
    let source: URL
    let allowed: Choice
    func signIn() async throws {
      let callback = CloudHandoffCallback(port: 49555, pathToken: String(repeating: "a", count: 32))
      let url = try await account.beginSignIn(callback: callback, provider: "google")
      try await fixture.server.authorize(url)
      let state = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value)
      try await account.finishSignIn(code: "fixture-code", state: state, callback: callback)
    }
  }

  private func pair(projectReady: Bool = true, fetchMeter: CodeArrivalFetchMeter? = nil) async throws -> Pair {
    let root = Self.fixtureRoot.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // Each Mac's device keys are known before it signs in, so both trusted lists can
    // name the other Mac; the real sign-in later installs exactly these keys.
    let ka = BackendCloudAccountKeys.fresh(), kb = BackendCloudAccountKeys.fresh()
    let fa = try Self.fixture(keys: ka), fb = try Self.fixture(keys: kb)
    let da = try Self.registration(ka), db = try Self.registration(kb)
    let service = CloudUpgradeFixtureService(device: da.deviceId)
    let a = try await mac(root: root.appendingPathComponent("a"), fixture: fa, device: da, peers: [], service: service, projectReady: true)
    let b = try await mac(root: root.appendingPathComponent("b"), fixture: fb, device: db, peers: [da], service: service, projectReady: projectReady, fetchMeter: fetchMeter)
    return .init(root: root, a: a, b: b, service: service)
  }
  private static func fixture(keys: BackendCloudAccountKeys) throws -> CloudAccountFixture {
    let f = try CloudAccountFixture.make()
    let identity = BackendCloudAccountIdentity(configuration: f.identity.configuration, store: f.store.port(), http: f.server,
      clock: { f.clock.now() }, makeKeys: { keys })
    return .init(clock: f.clock, store: f.store, server: f.server, identity: identity,
      transport: CloudAccountFixtureTransport(identity: identity, server: f.server), outbox: f.outbox, account: f.account,
      trustSlot: f.trustSlot, trust: f.trust, remoteInput: f.remoteInput)
  }
  /// The registration `BackendCloudAccountIdentity.deviceRegistration()` returns for these keys after sign-in.
  private static func registration(_ keys: BackendCloudAccountKeys) throws -> CloudDeviceRegistration {
    func jwk(_ point: Data) -> CloudPublicJWK {
      .init(kty: "EC", crv: "P-256", x: BackendCloudAccountIdentity.base64(Data(point[1..<33])), y: BackendCloudAccountIdentity.base64(Data(point[33..<65])))
    }
    let sign = try P256.Signing.PrivateKey(rawRepresentation: keys.signing).publicKey.x963Representation
    let wrap = try P256.KeyAgreement.PrivateKey(rawRepresentation: keys.wrapping).publicKey.x963Representation
    return .init(deviceId: keys.deviceId, label: "Fixture Mac", platform: .macos, appVersion: "0",
      signPublicJwk: jwk(sign), wrapPublicJwk: jwk(wrap))
  }
  private func mac(root: URL, fixture: CloudAccountFixture, device: CloudDeviceRegistration,
    peers: [CloudDeviceRegistration], service: CloudUpgradeFixtureService, projectReady: Bool,
    fetchMeter: CodeArrivalFetchMeter? = nil) async throws -> Mac {
    let data = root.appendingPathComponent("data"), home = root.appendingPathComponent("home")
    let source = home.appendingPathComponent("Work/Original")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    let registry = BackendPROJRegistry(fileURL: data.appendingPathComponent("projects.json"))
    if projectReady { _ = try await registry.save(.init(id: "project-code", name: "Original", folders: [source.path])) }
    let folders = BackendProjectFolders(file: data.appendingPathComponent("folders.json"), registry: registry, home: home.path, protected: [data.path])
    let subject = CloudSubject(issuer: fixture.identity.configuration.issuer, sub: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
    let slot = CloudTrustFixtureSlot()
    slot.put(try CloudWire.canonical(BackendCloudTrustedList(subject: subject, revision: 1,
      devices: ([device] + peers).map { d in
        .init(deviceId: d.deviceId, signKey: d.signPublicJwk, keyId: BackendCloudDeviceCode.keyId(d.signPublicJwk)!,
          name: "Fixture Mac", trust: "trusted", how: d.deviceId == device.deviceId ? "self" : "account", trustedAt: 1_000)
      })))
    let trust = BackendCloudTrustStore(subject: subject, slot: slot.port(), pressRefused: { false })
    let brain = try CloudSyncContent(subject: subject.sub, epoch: 1, keyProvider: { _ in Data(0..<32) })
    let local = CloudSecretsFixtureLocal()
    try await local.saveVerified(.init(subject: subject, deviceId: device.deviceId, epoch: 1, version: CloudSequence(1), root: Data(32..<64),
      recoveryPublicKey: device.wrapPublicJwk, acknowledged: true))
    let secrets = CloudSecretsContent(subject: subject, deviceId: device.deviceId, local: local,
      // The service's gate answer is fresh for five minutes; without its expiry saved passwords stay shut.
      policy: .init(capabilities: { .init(features: ["cloud"], storageEntitled: true, aiSubscriptionsEnabled: false,
        expiresAt: Int64(Date().timeIntervalSince1970 * 1000) + 300_000) }))
    let store = try CloudSyncStore(root: data.appendingPathComponent("sync"), subject: subject)
    let identity = fixture.identity
    let engine = try CloudSyncEngine(store: store, transport: service, objects: service, content: brain,
      budget: CloudSyncBudget(store: store), subject: subject.sub, deviceId: device.deviceId, epoch: 1,
      brainDomains: ["backup"], secretsDomains: [], secretsContent: secrets,
      signer: { bytes in BackendCloudAccountIdentity.base64(try await identity.signDevicePayload(bytes)) }, trust: trust)
    let allowed = Choice()
    // The released project-folders root owner, as the app wires it.
    let roots = BackendCloudProjectFolderRoots(registry: registry, folders: folders, file: data.appendingPathComponent("project-folder-roots.json"), protected: [data.path])
    let code = try BackendCloudCodeBackup(directory: data.appendingPathComponent("code"), deviceId: device.deviceId,
      brain: brain, secrets: secrets, outbox: engine, fetch: { ref, source in
        if let fetchMeter { return try await fetchMeter.fetch(ref, source: source, engine: engine) }
        return try await engine.sealedFile(ref, sourceId: source)
      },
      projects: { try PROJProjects.registeredProjects(await registry.snapshot()) }, roots: { try await roots.resolve($0) },
      recover: { _, path, package, scratch, current in
        _ = try await BackendCodeBackupCloudRecovery.place(package: package, folder: URL(fileURLWithPath: path), scratch: scratch, current: current)
      }, allowed: { allowed.withLock { $0 } })
    // This is the account's actual factory connection, not a test calling Get code.
    let account = BackendCloudAccount(configuration: identity.configuration, identity: identity, http: fixture.server,
      ports: {
        try await code.start()
        return .init(transport: fixture.transport, outbox: engine, trust: fixture.trust, seal: { await code.stop(); await engine.stop() })
      }, clock: { fixture.clock.now() }, monotonic: { fixture.clock.monotonic() })
    return .init(fixture: fixture, device: device, engine: engine, code: code, account: account, registry: registry,
      folders: folders, roots: roots, secrets: local, data: data, source: source, allowed: allowed)
  }
  private func stop(_ pair: Pair) async {
    await pair.a.code.stop(); await pair.b.code.stop()
    await pair.a.engine.stop(); await pair.b.engine.stop()
    try? FileManager.default.removeItem(at: pair.root)
  }
  private func write(_ root: URL, _ path: String, _ text: String) throws {
    let file = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: file)
  }
  private func read(_ root: URL, _ path: String) throws -> String { String(decoding: try Data(contentsOf: root.appendingPathComponent(path)), as: UTF8.self) }
  @discardableResult private func git(_ root: URL, _ args: [String]) throws -> String {
    let process = Process(), output = Pipe(), error = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-c", "init.defaultBranch=main"] + args
    process.currentDirectoryURL = root
    process.environment = ["HOME": root.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_LFS_SKIP_SMUDGE": "1",
      // A Mac's folder without its own repository must never read or change the repository around the fixtures.
      "GIT_CEILING_DIRECTORIES": Self.fixtureRoot.path]
    process.standardOutput = output; process.standardError = error
    try process.run()
    let bytes = output.fileHandleForReading.readDataToEndOfFile()
    let diagnostic = error.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw NSError(domain: "fixture-git", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: String(decoding: diagnostic, as: UTF8.self)]) }
    return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }
  private func seed(_ root: URL, nested: Bool = false) throws {
    try git(root, ["init", "-q"])
    try write(root, "source.swift", "committed\n")
    try write(root, "deleted.txt", "delete me\n")
    try write(root, ".gitignore", "ignored/\n.env\n")
    try git(root, ["add", "."]); try git(root, ["commit", "-qm", "initial"])
    try git(root, ["remote", "add", "origin", "ssh://git@forge.example.invalid/team/code.git"])
    try write(root, "source.swift", "staged\n"); try git(root, ["add", "source.swift"])
    try write(root, "source.swift", "unfinished\n")
    try FileManager.default.removeItem(at: root.appendingPathComponent("deleted.txt"))
    try write(root, "ignored/important.log", "ignored work\n")
    try write(root, ".env", "FIXTURE_VALUE=synthetic\n")
    try write(root, "untracked.txt", "new work\n")
    if nested {
      let child = root.appendingPathComponent("nested/child")
      try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
      try seed(child)
    }
  }
  private func upload(_ pair: Pair) async throws {
    try await pair.a.signIn()
    try await flushA(pair)
    await pair.a.engine.stop() // B must get everything with A offline.
    await pair.service.switchDevice(pair.b.device.deviceId)
  }
  private func flushA(_ pair: Pair) async throws {
    for _ in 0..<100 {
      _ = try? await pair.a.engine.flush()
      if try await pair.a.engine.restoreProgress().queued == 0 { break }
      try await Task.sleep(for: .milliseconds(20))
    }
    let count = await pair.service.operationCount()
    let waiting = try await pair.a.code.sourceInventory().flatMap(\.blockedReasons)
    XCTAssertGreaterThan(count, 0, "Mac A really committed a signed pack; Mac A says: \(waiting)")
    let queued = try await pair.a.engine.restoreProgress().queued
    XCTAssertEqual(queued, 0)
  }

  func testSignInAloneArrivesWithUnfinishedIgnoredNestedAndNonGitHubCode() async throws {
    let pair = try await pair()
    do {
      try seed(pair.a.source, nested: true)
      let expectedIndex = try git(pair.a.source, ["ls-files", "--stage"])
      let expectedHead = try git(pair.a.source, ["rev-parse", "HEAD"])
      try await upload(pair)
      XCTAssertFalse(FileManager.default.fileExists(atPath: pair.b.source.appendingPathComponent(".git").path))
      try await pair.b.signIn()
      XCTAssertEqual(try read(pair.b.source, "source.swift"), "unfinished\n")
      XCTAssertEqual(try read(pair.b.source, "ignored/important.log"), "ignored work\n")
      XCTAssertEqual(try read(pair.b.source, ".env"), "FIXTURE_VALUE=synthetic\n")
      XCTAssertEqual(try read(pair.b.source, "nested/child/source.swift"), "unfinished\n")
      XCTAssertEqual(try git(pair.b.source, ["rev-parse", "HEAD"]), expectedHead)
      XCTAssertEqual(try git(pair.b.source, ["ls-files", "--stage"]), expectedIndex)
      XCTAssertEqual(try git(pair.b.source, ["remote", "get-url", "origin"]), "ssh://git@forge.example.invalid/team/code.git")
      XCTAssertFalse(FileManager.default.fileExists(atPath: pair.b.source.appendingPathComponent("deleted.txt").path))
      // The progress row reads the code owner's own count on B: the one project is here, nothing still coming.
      let code = await pair.b.engine.placementProgress().first { $0.kind == .code }
      XCTAssertEqual(code?.counts.arrivedItems.value, 1)
      XCTAssertEqual(code?.complete, true)
      XCTAssertEqual(CloudReleasedProgress.rows(code.map { [$0] } ?? [], caughtUp: true).first { $0.kind == .code }?.text, "1 here")
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  /// A project with two folders: each folder's code lands in the folder the project-folders owner gives that same
  /// folder on Mac B (the main one, and the other one's own place), never by its position in either Mac's list.
  func testTwoFolderProjectArrivesInTheRightFoldersOnMacB() async throws {
    let pair = try await pair()
    do {
      let second = pair.a.source.deletingLastPathComponent().appendingPathComponent("Second")
      try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
      _ = try await pair.a.registry.save(.init(id: "project-code", name: "Original", folders: [pair.a.source.path, second.path]))
      try seed(pair.a.source); try seed(second)
      try write(pair.a.source, "which.txt", "original folder\n"); try write(second, "which.txt", "second folder\n")
      let mapA = try await pair.a.roots.roots(), main = CloudProjectFoldersRules.key(projectId: "project-code")
      let mainA = try XCTUnwrap(mapA[main])
      let (otherKey, otherA) = try XCTUnwrap(mapA.first { $0.key.hasPrefix(main + "-r") })
      // d24: one code copy waits in the queue at a time, so the second folder goes at the look after the first is up.
      try await pair.a.signIn(); try await flushA(pair)
      await pair.a.code.look(); try await flushA(pair)
      await pair.a.engine.stop(); await pair.service.switchDevice(pair.b.device.deviceId)
      try await pair.b.signIn()
      let mapB = try await pair.b.roots.roots()
      let mainB = try XCTUnwrap(mapB[main]), otherB = try XCTUnwrap(mapB[otherKey])
      XCTAssertEqual(mainB.path, pair.b.source.path)
      XCTAssertEqual(try read(mainB, "which.txt"), try read(mainA, "which.txt"))
      XCTAssertEqual(try read(otherB, "which.txt"), try read(otherA, "which.txt"))
      XCTAssertEqual(try git(otherB, ["rev-parse", "HEAD"]), try git(otherA, ["rev-parse", "HEAD"]))
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  func testCodeWaitsForItsProjectAndUsesTheProjectFolderOwnersDestination() async throws {
    let pair = try await pair(projectReady: false)
    do {
      try seed(pair.a.source)
      try await upload(pair)
      try await pair.b.signIn()
      // Waiting for its project: the row says the code is still coming, never "here".
      let waiting = await pair.b.engine.placementProgress().first { $0.kind == .code }
      XCTAssertEqual(waiting?.counts.arrivedItems.value, 0)
      XCTAssertEqual(waiting?.counts.arrivingItems.value, 1)
      _ = try await pair.b.registry.save(.init(id: "project-code", name: "Arrived"))
      let rows = await pair.b.folders.placeMissing()
      let folder = try XCTUnwrap(rows.first { $0.projectID == "project-code" }?.folder)
      await pair.b.code.look() // same event used by the native folder-added callback
      XCTAssertEqual(try read(URL(fileURLWithPath: folder), "source.swift"), "unfinished\n")
      XCTAssertFalse(FileManager.default.fileExists(atPath: pair.b.source.appendingPathComponent("source.swift").path))
      let placed = await pair.b.engine.placementProgress().first { $0.kind == .code }
      XCTAssertEqual(placed?.counts.arrivedItems.value, 1)
      XCTAssertEqual(placed?.counts.arrivingItems.value, 0)
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  func testLockedHistoryKeyPublishesNoIncompleteCodeSnapshot() async throws {
    let pair = try await pair()
    do {
      try seed(pair.a.source)
      await pair.a.secrets.loseKey()
      try await pair.a.signIn()
      let snapshot = try await pair.a.code.snapshot(cut: .init(snapshotId: UUID().uuidString.lowercased(), at: 1, watermarks: [:]))
      XCTAssertTrue(snapshot.operations.isEmpty)
      let queued = try await pair.a.engine.restoreProgress().queued
      XCTAssertEqual(queued, 0)
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  func testExistingBootFilesAreKeptWhileCodeArrives() async throws {
    let pair = try await pair()
    do {
      try seed(pair.a.source)
      try write(pair.a.source, "AGENTS.md", "from A\n")
      try write(pair.b.source, "AGENTS.md", "B keeps its own\n")
      try await upload(pair); try await pair.b.signIn()
      XCTAssertEqual(try read(pair.b.source, "AGENTS.md"), "B keeps its own\n")
      XCTAssertEqual(try read(pair.b.source, "source.swift"), "unfinished\n")
      XCTAssertFalse(try git(pair.b.source, ["rev-parse", "HEAD"]).isEmpty)
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  /// The old sealed backup is about 72 MB, with hundreds of unfinished files.
  /// Half already exist as newer local work on B. A is offline throughout arrival.
  func testSeventyTwoMBBackupArrivesWithinMinutesAndKeepsEveryNewerLocalFile() async throws {
    let meter = CodeArrivalFetchMeter(), pair = try await pair(fetchMeter: meter)
    func bytes(_ index: Int, local: Bool) -> Data {
      var value = Data(repeating: local ? 0x7e : 0x35, count: 100_000)
      let prefix = Data((String(index) + (local ? "-newer-local" : "-old-backup")).utf8)
      value.replaceSubrange(0..<prefix.count, with: prefix)
      return value
    }
    do {
      try seed(pair.a.source)
      let oldFiles = pair.a.source.appendingPathComponent("unfinished"), localFiles = pair.b.source.appendingPathComponent("unfinished")
      try FileManager.default.createDirectory(at: oldFiles, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: localFiles, withIntermediateDirectories: true)
      for index in 0..<720 {
        let name = String(format: "%04d.bin", index)
        try bytes(index, local: false).write(to: oldFiles.appendingPathComponent(name))
        if index.isMultiple(of: 2) {
          let file = localFiles.appendingPathComponent(name)
          try bytes(index, local: true).write(to: file)
          try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: file.path)
        }
      }
      try await upload(pair)
      let clock = ContinuousClock(), start = clock.now
      try await pair.b.signIn()
      let elapsed = start.duration(to: clock.now)
      XCTAssertLessThan(elapsed, .seconds(120), "72 MB local fixture arrival must complete within two minutes")
      for index in 0..<720 {
        XCTAssertEqual(try Data(contentsOf: localFiles.appendingPathComponent(String(format: "%04d.bin", index))), bytes(index, local: index.isMultiple(of: 2)))
      }
      XCTAssertEqual(try read(pair.b.source, "source.swift"), "unfinished\n")
      XCTAssertFalse(try git(pair.b.source, ["rev-parse", "HEAD"]).isEmpty)
      let fetched = await meter.result()
      XCTAssertGreaterThan(fetched.peak, 1, "independent sealed objects must overlap on the real clock")
      XCTAssertLessThanOrEqual(fetched.peak, 6)
      XCTAssertTrue(fetched.calls.values.allSatisfy { $0 == 1 }, "packed small files fetch/open their shared object once")
      let progress = await pair.b.engine.placementProgress().first { $0.kind == .code }
      XCTAssertEqual(progress?.counts.arrivedItems.value, 1)
      XCTAssertEqual(progress?.counts.arrivingItems.value, 0)
      print("code arrival fixture: 720 files, 72,000,000 bytes, 360 newer files kept; elapsed \(elapsed); peak fetches \(fetched.peak)")
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  /// A project with a '../' link and an absolute link (as our own repository has) arrives on a clean Mac B with
  /// every file, and each link is there again as the same link, its target exactly as written.
  func testProjectWithDotDotAndAbsoluteLinksArrivesWithEveryFileAndTheSameLinks() async throws {
    let pair = try await pair()
    do {
      try seed(pair.a.source)
      try write(pair.a.source, "shared/main.swift", "shared\n")
      try write(pair.a.source, "Sources/Helper/other.swift", "other\n")
      let fm = FileManager.default
      try fm.createSymbolicLink(atPath: pair.a.source.appendingPathComponent("Sources/Helper/main.swift").path, withDestinationPath: "../../shared/main.swift")
      try fm.createSymbolicLink(atPath: pair.a.source.appendingPathComponent("tool").path, withDestinationPath: "/Library/td-fixture-absent/tool")
      try git(pair.a.source, ["add", "shared", "Sources", "tool"])
      let expectedIndex = try git(pair.a.source, ["ls-files", "--stage"])
      try await upload(pair)
      try await pair.b.signIn()
      XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: pair.b.source.appendingPathComponent("Sources/Helper/main.swift").path), "../../shared/main.swift")
      XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: pair.b.source.appendingPathComponent("tool").path), "/Library/td-fixture-absent/tool")
      XCTAssertEqual(try read(pair.b.source, "Sources/Helper/main.swift"), "shared\n") // the '../' link works again on Mac B
      XCTAssertEqual(try read(pair.b.source, "Sources/Helper/other.swift"), "other\n")
      XCTAssertEqual(try read(pair.b.source, "source.swift"), "unfinished\n")
      XCTAssertEqual(try read(pair.b.source, "untracked.txt"), "new work\n")
      XCTAssertEqual(try read(pair.b.source, ".env"), "FIXTURE_VALUE=synthetic\n")
      XCTAssertEqual(try git(pair.b.source, ["ls-files", "--stage"]), expectedIndex)
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  /// Nothing is ever written through a link on Mac B: where B's folder holds its own link to outside the project,
  /// the arriving files under that path are left out alone (B's link and its target untouched); everything else arrives.
  func testArrivingFileIsNeverWrittenThroughALinkToOutsideTheProject() async throws {
    let pair = try await pair()
    do {
      try seed(pair.a.source)
      try write(pair.a.source, "out/evil.txt", "must not leave the project\n")
      let outside = pair.root.appendingPathComponent("outside")
      try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(atPath: pair.b.source.appendingPathComponent("out").path, withDestinationPath: outside.path)
      try await upload(pair)
      try await pair.b.signIn()
      XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
      XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: pair.b.source.appendingPathComponent("out").path), outside.path)
      XCTAssertEqual(try read(pair.b.source, "source.swift"), "unfinished\n")
      XCTAssertEqual(try read(pair.b.source, "untracked.txt"), "new work\n")
      XCTAssertFalse(try git(pair.b.source, ["rev-parse", "HEAD"]).isEmpty)
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  func testExistingRepositoryIsNeverRewrittenBySignIn() async throws {
    let pair = try await pair()
    do {
      try seed(pair.a.source); try seed(pair.b.source)
      try write(pair.b.source, "source.swift", "my live work\n")
      let head = try git(pair.b.source, ["rev-parse", "HEAD"])
      try await upload(pair); try await pair.b.signIn()
      XCTAssertEqual(try read(pair.b.source, "source.swift"), "my live work\n")
      XCTAssertEqual(try git(pair.b.source, ["rev-parse", "HEAD"]), head)
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  func testOffChoiceDoesNotCaptureOrPlaceCode() async throws {
    let pair = try await pair()
    do {
      try seed(pair.a.source)
      pair.a.allowed.withLock { $0 = false }
      await pair.a.code.look()
      let snapshot = try await pair.a.code.snapshot(cut: .init(snapshotId: UUID().uuidString.lowercased(), at: 1, watermarks: [:]))
      XCTAssertTrue(snapshot.operations.isEmpty)
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  func testUnbornRepositoryAndStagedFilesArrive() async throws {
    let pair = try await pair()
    do {
      try git(pair.a.source, ["init", "-q"])
      try write(pair.a.source, "first.swift", "not committed yet\n")
      try git(pair.a.source, ["add", "first.swift"])
      try await upload(pair); try await pair.b.signIn()
      XCTAssertEqual(try read(pair.b.source, "first.swift"), "not committed yet\n")
      XCTAssertEqual(try git(pair.b.source, ["ls-files", "--stage"]), try git(pair.a.source, ["ls-files", "--stage"]))
      XCTAssertEqual(try git(pair.b.source, ["symbolic-ref", "HEAD"]), "refs/heads/main")
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  func testAllStashesAndDetachedHeadArriveWithoutAProvider() async throws {
    let pair = try await pair()
    do {
      try seed(pair.a.source)
      try git(pair.a.source, ["stash", "push", "-u", "-m", "first unfinished change"])
      try write(pair.a.source, "source.swift", "second stash\n")
      try git(pair.a.source, ["stash", "push", "-m", "second unfinished change"])
      try git(pair.a.source, ["checkout", "--detach", "-q"])
      let stashIds = try git(pair.a.source, ["reflog", "show", "--format=%H", "refs/stash"])
      let head = try git(pair.a.source, ["rev-parse", "HEAD"])
      try await upload(pair); try await pair.b.signIn()
      XCTAssertEqual(try git(pair.b.source, ["reflog", "show", "--format=%H", "refs/stash"]), stashIds)
      XCTAssertEqual(try git(pair.b.source, ["rev-parse", "HEAD"]), head)
      XCTAssertEqual(try read(pair.b.source, "source.swift"), "committed\n")
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  func testHistoricalLFSPayloadAndCurrentLargeBytesArrive() async throws {
    let pair = try await pair()
    do {
      try seed(pair.a.source)
      let bytes = Data(repeating: 0x5a, count: 1_100_333)
      let hash = CloudBackupDigest.sha256(bytes)
      try write(pair.a.source, ".gitattributes", "large.bin filter=lfs diff=lfs merge=lfs -text\n")
      try write(pair.a.source, "large.bin", "version https://git-lfs.github.com/spec/v1\noid sha256:" + hash + "\nsize " + String(bytes.count) + "\n")
      try git(pair.a.source, ["add", ".gitattributes", "large.bin"])
      try git(pair.a.source, ["commit", "-qm", "large pointer"])
      let object = ".git/lfs/objects/" + hash.prefix(2) + "/" + hash.dropFirst(2).prefix(2) + "/" + hash
      let file = pair.a.source.appendingPathComponent(object)
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      try bytes.write(to: file)
      try bytes.write(to: pair.a.source.appendingPathComponent("large.bin"))
      try await upload(pair); try await pair.b.signIn()
      XCTAssertEqual(try Data(contentsOf: pair.b.source.appendingPathComponent("large.bin")), bytes)
      XCTAssertEqual(try Data(contentsOf: pair.b.source.appendingPathComponent(object)), bytes)
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  func testLocalAbsenceKeepsTheOlderSealedOriginalAndNeverRestoresItLocally() async throws {
    let pair = try await pair()
    do {
      try seed(pair.a.source)
      try await pair.a.signIn(); try await flushA(pair)
      try FileManager.default.removeItem(at: pair.a.source.appendingPathComponent("ignored/important.log"))
      await pair.a.code.look(); try await flushA(pair)
      XCTAssertFalse(FileManager.default.fileExists(atPath: pair.a.source.appendingPathComponent("ignored/important.log").path))
      await pair.a.engine.stop(); await pair.service.switchDevice(pair.b.device.deviceId)
      try await pair.b.signIn()
      XCTAssertEqual(try read(pair.b.source, "ignored/important.log"), "ignored work\n")
      try FileManager.default.removeItem(at: pair.b.source.appendingPathComponent("source.swift"))
      await pair.b.code.look()
      XCTAssertFalse(FileManager.default.fileExists(atPath: pair.b.source.appendingPathComponent("source.swift").path))
    } catch { await stop(pair); throw error }
    await stop(pair)
  }

  func testProjectWithASQLiteFileArrivesWithTheDatabaseReadable() async throws {
    let pair = try await pair()
    do {
      try seed(pair.a.source)
      let file = pair.a.source.appendingPathComponent("data/app.sqlite")
      try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
      var db: OpaquePointer?
      XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
      XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE items(value TEXT); INSERT INTO items VALUES('arrived');", nil, nil, nil), SQLITE_OK)
      sqlite3_close(db)
      try await upload(pair); try await pair.b.signIn()
      XCTAssertEqual(try read(pair.b.source, "source.swift"), "unfinished\n")
      var copy: OpaquePointer?, statement: OpaquePointer?
      XCTAssertEqual(sqlite3_open_v2(pair.b.source.appendingPathComponent("data/app.sqlite").path, &copy, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
      defer { sqlite3_close(copy) }
      XCTAssertEqual(sqlite3_prepare_v2(copy, "SELECT value FROM items", -1, &statement, nil), SQLITE_OK)
      defer { sqlite3_finalize(statement) }
      XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
      XCTAssertEqual(sqlite3_column_text(statement, 0).map { String(cString: $0) }, "arrived")
    } catch { await stop(pair); throw error }
    await stop(pair)
  }
}
