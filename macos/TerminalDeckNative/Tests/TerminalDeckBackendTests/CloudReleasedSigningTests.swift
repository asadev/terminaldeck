import CryptoKit
import Foundation
import Security
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

private final class ReleasedSigningClock: @unchecked Sendable {
  private let lock = NSLock()
  private var value = CloudSecretsFixtureServer.now
  func now() -> Int64 { lock.withLock { value } }
  func advance(_ delta: Int64) { lock.withLock { value += delta } }
}

/// The real Security operations, except that the keychain question is answered "Deny" while `deny` is set.
private final class DenyingSigningOperations: BackendNativeSigningOwner.Operations, @unchecked Sendable {
  private let real: BackendNativeSigningOwner.SecurityOperations
  private let lock = NSLock()
  private var denying = true, asked = 0
  private let denialStatus: OSStatus
  init(managed: String, denialStatus: OSStatus = errSecUserCanceled) {
    real = .init(managedDestination: managed); self.denialStatus = denialStatus
  }
  var deny: Bool { get { lock.withLock { denying } } set { lock.withLock { denying = newValue } } }
  var exports: Int { lock.withLock { asked } }
  func isLoginKeychain(_ source: String) -> Bool { true }
  func sourceKeychains() throws -> [String] { try real.sourceKeychains() }
  func identities(in source: String) throws -> [BackendNativeSigningOwner.LogicalIdentity] { try real.identities(in: source) }
  func export(_ identity: BackendNativeSigningOwner.LogicalIdentity, password: Data) throws -> Data {
    let refuse = lock.withLock { asked += 1; return denying }
    if refuse { throw BackendNativeSigningOwner.Failure.nativeStatus(denialStatus) }
    return try real.export(identity, password: password)
  }
  func inspectExport(_ bytes: Data, password: Data) throws -> BackendNativeSigningOwner.ExportInspection { try real.inspectExport(bytes, password: password) }
  func randomPassword() throws -> Data { try real.randomPassword() }
  func createIsolated(at path: String, password: Data) throws { try real.createIsolated(at: path, password: password) }
  func unlock(at path: String, password: Data) throws { try real.unlock(at: path, password: password) }
  func importIdentity(_ bytes: Data, at path: String, password: Data) throws { try real.importIdentity(bytes, at: path, password: password) }
  func addCertificate(_ bytes: Data, at path: String) throws { try real.addCertificate(bytes, at: path) }
  func inspect(at path: String) throws -> BackendNativeSigningOwner.Inspection { try real.inspect(at: path) }
  func remove(certificateDER: Data, identity: Bool, at path: String) throws { try real.remove(certificateDER: certificateDER, identity: identity, at: path) }
}

/// Real Security operations with an extra identity whose export fails with `changed` because its key pair no longer matches.
private final class UnmatchedFirstSigningOperations: BackendNativeSigningOwner.Operations, @unchecked Sendable {
  private let real: BackendNativeSigningOwner.SecurityOperations
  private let lock = NSLock()
  private var refusedExports = 0
  static let unmatched = Data("fixture-unmatched-identity".utf8)
  init(managed: String) { real = .init(managedDestination: managed) }
  var failed: Int { lock.withLock { refusedExports } }
  func sourceKeychains() throws -> [String] { try real.sourceKeychains() }
  func identities(in source: String) throws -> [BackendNativeSigningOwner.LogicalIdentity] {
    [.init(source: source, certificateDER: Self.unmatched, chainDER: [Self.unmatched], purpose: .unclassifiedIdentity)]
      + (try real.identities(in: source))
  }
  func export(_ identity: BackendNativeSigningOwner.LogicalIdentity, password: Data) throws -> Data {
    if identity.certificateDER == Self.unmatched {
      lock.withLock { refusedExports += 1 }
      throw BackendNativeSigningOwner.Failure.changed
    }
    return try real.export(identity, password: password)
  }
  func inspectExport(_ bytes: Data, password: Data) throws -> BackendNativeSigningOwner.ExportInspection { try real.inspectExport(bytes, password: password) }
  func randomPassword() throws -> Data { try real.randomPassword() }
  func createIsolated(at path: String, password: Data) throws { try real.createIsolated(at: path, password: password) }
  func unlock(at path: String, password: Data) throws { try real.unlock(at: path, password: password) }
  func importIdentity(_ bytes: Data, at path: String, password: Data) throws { try real.importIdentity(bytes, at: path, password: password) }
  func addCertificate(_ bytes: Data, at path: String) throws { try real.addCertificate(bytes, at: path) }
  func inspect(at path: String) throws -> BackendNativeSigningOwner.Inspection { try real.inspect(at: path) }
  func remove(certificateDER: Data, identity: Bool, at path: String) throws { try real.remove(certificateDER: certificateDER, identity: identity, at: path) }
}

/// Real Security operations with a second keychain whose listing fails while
/// `failSecond` is set, and a count of exports.
private final class LaterFailureSigningOperations: BackendNativeSigningOwner.Operations, @unchecked Sendable {
  static let second = "/fixture/second-source.keychain-db"
  private let real: BackendNativeSigningOwner.SecurityOperations
  private let lock = NSLock()
  private var failing = true, made = 0
  init(managed: String) { real = .init(managedDestination: managed) }
  var failSecond: Bool { get { lock.withLock { failing } } set { lock.withLock { failing = newValue } } }
  var exports: Int { lock.withLock { made } }
  func sourceKeychains() throws -> [String] { try real.sourceKeychains() }
  func identities(in source: String) throws -> [BackendNativeSigningOwner.LogicalIdentity] {
    guard source == Self.second else { return try real.identities(in: source) }
    if failSecond { throw BackendNativeSigningOwner.Failure.nativeStatus(errSecInvalidKeychain) }
    return []
  }
  func export(_ identity: BackendNativeSigningOwner.LogicalIdentity, password: Data) throws -> Data {
    lock.withLock { made += 1 }
    return try real.export(identity, password: password)
  }
  func inspectExport(_ bytes: Data, password: Data) throws -> BackendNativeSigningOwner.ExportInspection { try real.inspectExport(bytes, password: password) }
  func randomPassword() throws -> Data { try real.randomPassword() }
  func createIsolated(at path: String, password: Data) throws { try real.createIsolated(at: path, password: password) }
  func unlock(at path: String, password: Data) throws { try real.unlock(at: path, password: password) }
  func importIdentity(_ bytes: Data, at path: String, password: Data) throws { try real.importIdentity(bytes, at: path, password: password) }
  func addCertificate(_ bytes: Data, at path: String) throws { try real.addCertificate(bytes, at: path) }
  func inspect(at path: String) throws -> BackendNativeSigningOwner.Inspection { try real.inspect(at: path) }
  func remove(certificateDER: Data, identity: Bool, at path: String) throws { try real.remove(certificateDER: certificateDER, identity: identity, at: path) }
}

/// Synthetic certificates and export outcomes. These tests never call the system Keychain.
private final class RestrictedSigningExports: BackendNativeSigningOwner.Operations, @unchecked Sendable {
  private struct Attempt {
    let source: String
    let leaf: Data
    let interactive: Bool
  }
  let source = "/fixture/login.keychain-db"
  let auxiliary = "/fixture/orchard-signing.keychain-db"
  let secondAuxiliary = "/fixture/orchard-build.keychain-db"
  private let lock = NSLock()
  private var calls: [Attempt] = []
  private var lockedSources: Set<String> = []
  private let certificates: [Data]
  private let invalidChain: Bool
  private let withIssuer: Data?
  private let copies: [String: [UInt8]]
  private let refusals: [String: OSStatus]
  init(_ ids: [UInt8], invalidChain: Bool = false, withIssuer: UInt8? = nil,
    copies: [String: [UInt8]] = [:], refusals: [String: OSStatus] = [:]) {
    certificates = ids.map { Data([$0]) }
    self.invalidChain = invalidChain
    self.withIssuer = withIssuer.map { Data([$0]) }
    self.copies = copies
    self.refusals = refusals
  }
  func attempts(for id: UInt8, in source: String? = nil) -> [Bool] {
    lock.withLock { calls.filter { $0.leaf == Data([id]) && (source == nil || $0.source == source) }.map(\.interactive) }
  }
  var auxiliaryAttempts: [Bool] { lock.withLock { calls.filter { !isLoginKeychain($0.source) }.map(\.interactive) } }
  func isLoginKeychain(_ source: String) -> Bool { source == self.source }
  func setLockedSources(_ sources: Set<String>) { lock.withLock { lockedSources = sources } }
  func hasLockedSigningCertificates(in source: String) throws -> Bool { lock.withLock { lockedSources.contains(source) } }
  func identities(in source: String) throws -> [BackendNativeSigningOwner.LogicalIdentity] {
    XCTAssertFalse(try hasLockedSigningCertificates(in: source), "A locked build keychain needs no identity query")
    let available = copies[source]?.map { Data([$0]) }
      ?? (isLoginKeychain(source) ? certificates : [Data([source == auxiliary ? 4 : 5])])
    return available.map { leaf in
      .init(source: source, certificateDER: leaf, chainDER: chain(for: leaf), purpose: .codeSigning)
    }
  }
  func export(_ identity: BackendNativeSigningOwner.LogicalIdentity, password: Data) throws -> Data {
    try export(identity, password: password, allowInteraction: false)
  }
  func export(_ identity: BackendNativeSigningOwner.LogicalIdentity, password: Data, allowInteraction: Bool) throws -> Data {
    let id = identity.certificateDER
    lock.withLock { calls.append(.init(source: identity.source, leaf: id, interactive: allowInteraction)) }
    if let refusal = refusals[identity.source] { throw BackendNativeSigningOwner.Failure.nativeStatus(refusal) }
    if !isLoginKeychain(identity.source) {
      if identity.source == secondAuxiliary { throw BackendNativeSigningOwner.Failure.nativeStatus(errSecNotAvailable) }
      return id
    }
    if allowInteraction { XCTAssertTrue(Thread.isMainThread) }
    if invalidChain { return id }
    if id == withIssuer { throw BackendNativeSigningOwner.Failure.nativeStatus(errSecAuthFailed) }
    guard allowInteraction else { throw BackendNativeSigningOwner.Failure.nativeStatus(errSecNotAvailable) }
    if id == Data([1]) { throw BackendNativeSigningOwner.Failure.nativeStatus(errSecUserCanceled) }
    if id == Data([2]) { throw BackendNativeSigningOwner.Failure.nativeStatus(errSecNotAvailable) }
    return id
  }
  private func chain(for leaf: Data) -> [Data] { leaf == withIssuer ? [leaf, Data([0])] : [leaf] }
  func inspectExport(_ bytes: Data, password: Data) throws -> BackendNativeSigningOwner.ExportInspection {
    .init(identityCertificateDER: [bytes], chainDER: invalidChain ? [] : chain(for: bytes))
  }
  func randomPassword() throws -> Data { Data("fixture".utf8) }
  func sourceKeychains() throws -> [String] { copies.isEmpty ? [source] : Array(copies.keys) }
  func createIsolated(at path: String, password: Data) throws { throw CloudFailure.unsupportedFormat }
  func unlock(at path: String, password: Data) throws { throw CloudFailure.unsupportedFormat }
  func importIdentity(_ bytes: Data, at path: String, password: Data) throws { throw CloudFailure.unsupportedFormat }
  func addCertificate(_ bytes: Data, at path: String) throws { throw CloudFailure.unsupportedFormat }
  func inspect(at path: String) throws -> BackendNativeSigningOwner.Inspection { throw CloudFailure.unsupportedFormat }
  func remove(certificateDER: Data, identity: Bool, at path: String) throws { throw CloudFailure.unsupportedFormat }
}

final class CloudReleasedSigningTests: XCTestCase, @unchecked Sendable {
  @MainActor
  func testSeventeenChainedSigningIdentitiesArriveAutomaticallyWithARealClock() async throws {
    let started = Date()
    let f = try CloudReleasedCredentialsFixture()
    var fixtures: [CloudReleasedCredentialsFixture] = []
    var sources: [CloudReleasedCredentialsFixture.Source] = []
    defer {
      for source in sources { source.close() }
      for fixture in fixtures { fixture.close() }
      f.close()
    }
    // Seventeen distinct private keys and local issuer chains, with ordinary names that
    // have no relationship to the app. Every keychain and destination is scratch-only.
    for _ in 0..<17 {
      let fixture = try CloudReleasedCredentialsFixture()
      fixtures.append(fixture)
      sources.append(try fixture.nativeSource(withIssuer: true))
    }
    let roots = sources.map { $0.keychain.path }
    let native = BackendNativeSigningOwner.SecurityOperations()
    let searchList = try native.sourceKeychains()
    let a = BackendCloudSigningStore(dataRoot: try f.folder("A"), roots: .init { .init(keychains: roots) },
      cipher: CloudReleasedCredentialsFixture.cipher(11), requireWriter: {})
    let b = try f.signing("B")
    defer { CloudReleasedCredentialsFixture.removeKeychain(b.keychain) }
    let clock: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }
    let sourceOwner = a.deleteRuleStore(stateRoot: try f.folder("A/project-secret-files"), gate: { true },
      macName: { _ in nil }, serviceClock: clock, now: clock)
    let destinationOwner = b.deleteRuleStore(stateRoot: try f.folder("B/project-secret-files"), gate: { true },
      macName: { _ in nil }, serviceClock: clock, now: clock)
    let server = CloudSecretsFixtureServer(), feed = CloudUpgradeFixtureService(device: "fixture")
    let sourceMac = try await f.mac("A", server: server, feed: feed, stores: [sourceOwner])
    await feed.switchDevice(sourceMac.client.device.deviceId)
    // No manual retry request: the ordinary graph seals and publishes the captured identities.
    await sourceMac.graph.catchUp()
    _ = try await sourceMac.engine.flush()
    let uploaded = await feed.segmentCount()
    XCTAssertGreaterThan(uploaded, 0)
    let destinationMac = try await f.mac("B", server: server, feed: feed, stores: [destinationOwner])
    XCTAssertFalse(FileManager.default.fileExists(atPath: b.keychain.path))
    try await CloudReleasedCredentialsFixture.signInB(destinationMac, with: sourceMac, feed: feed)
    let destination = try BackendNativeSigningOwner.SecurityOperations(managedDestination: b.keychain.path).inspect(at: b.keychain.path)
    XCTAssertEqual(Set(destination.identityCertificateDER), Set(sources.map(\.der)))
    for source in sources {
      XCTAssertEqual(source.chainDER.count, 2)
      XCTAssertTrue(source.chainDER.allSatisfy(destination.certificateDER.contains))
      XCTAssertTrue(try source.native.inspect(at: source.keychain.path).identityCertificateDER.contains(source.der))
    }
    let reopened = try f.signing("B")
    let diskRecords = try await reopened.capture()
    XCTAssertEqual(diskRecords.count, 17, "A new owner reads the destination's saved identities")
    XCTAssertEqual(try native.sourceKeychains(), searchList)
    XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0)
    await sourceMac.graph.seal()
    await destinationMac.graph.seal()
  }

  func testSamePassSavesTrustedCopyAfterRefusedOrUnavailableExport() async throws {
    for status in [errSecAuthFailed, errSecNotAvailable] {
      let f = try CloudReleasedCredentialsFixture()
      defer { f.close() }
      let first = "/fixture/first.keychain-db", trusted = "/fixture/trusted.keychain-db"
      let ops = RestrictedSigningExports([], withIssuer: 4, copies: [first: [4], trusted: [4]], refusals: [first: status])
      let roots = BackendCloudSigningRoots.configured(home: f.base, environment: [:], operations: ops)
      let store = BackendCloudSigningStore(dataRoot: try f.folder("A"), roots: roots,
        cipher: CloudReleasedCredentialsFixture.cipher(11), operations: ops, requireWriter: {})

      let rows = try await BackendCloudSigningStore.$retryRequest.withValue(.init()) { try await store.capture() }
      let problems = await store.captureProblems()
      XCTAssertEqual(rows.map(\.recordId), ["identity/" + CloudSecretsCrypto.hash(Data([4]))])
      XCTAssertTrue(problems.isEmpty)
      XCTAssertEqual(ops.attempts(for: 4, in: first), [false])
      XCTAssertEqual(ops.attempts(for: 4, in: trusted), [false])
    }
  }

  func testManualFallbackToLoginStaysQuietWithOrWithoutRememberedRefusal() async throws {
    for remembered in [false, true] {
      let f = try CloudReleasedCredentialsFixture()
      defer { f.close() }
      let first = "/fixture/first.keychain-db", login = "/fixture/login.keychain-db", trusted = "/fixture/trusted.keychain-db"
      let ops = RestrictedSigningExports([], copies: [first: [4], login: [4], trusted: [4]], refusals: [first: errSecAuthFailed])
      let store = BackendCloudSigningStore(dataRoot: try f.folder("A"),
        roots: .init { .init(keychains: [first, login, trusted]) },
        cipher: CloudReleasedCredentialsFixture.cipher(11), operations: ops, requireWriter: {})
      if remembered {
        ops.setLockedSources([first, trusted])
        _ = try await store.capture()
        ops.setLockedSources([])
      }
      let rows = try await BackendCloudSigningStore.$retryRequest.withValue(.init()) { try await store.capture() }
      XCTAssertEqual(rows.map(\.recordId), ["identity/" + CloudSecretsCrypto.hash(Data([4]))])
      XCTAssertEqual(ops.attempts(for: 4, in: login), remembered ? [false, false] : [false])
      XCTAssertEqual(ops.attempts(for: 4, in: trusted), [false])
    }
  }

  func testZeroRowsDoNotClaimOtherIdentitiesWereSaved() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let login = "/fixture/login.keychain-db", auxiliary = "/fixture/refused.keychain-db"
    let ops = RestrictedSigningExports([], copies: [login: [1, 2], auxiliary: [1]],
      refusals: [login: errSecAuthFailed, auxiliary: errSecAuthFailed])
    let store = BackendCloudSigningStore(dataRoot: try f.folder("A"), roots: .init {
      .init(keychains: [login, auxiliary])
    }, cipher: CloudReleasedCredentialsFixture.cipher(11), operations: ops, requireWriter: {})
    for _ in 0..<2 {
      let rows = try await store.capture()
      let problems = await store.captureProblems()
      XCTAssertTrue(rows.isEmpty)
      XCTAssertEqual(problems, [BackendCloudSigningStore.waitingForOK])
    }
  }

  func testRememberedRefusalStillLetsAnotherCopyExportOnTheNextPass() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let login = "/fixture/login.keychain-db", trusted = "/fixture/trusted.keychain-db"
    let ops = RestrictedSigningExports([], copies: [login: [4], trusted: [4]], refusals: [login: errSecAuthFailed])
    let roots = BackendCloudSigningRoots.configured(home: f.base, environment: [:], operations: ops)
    let store = BackendCloudSigningStore(dataRoot: try f.folder("A"), roots: roots,
      cipher: CloudReleasedCredentialsFixture.cipher(11), operations: ops, requireWriter: {})
    ops.setLockedSources([trusted])

    let first = try await store.capture()
    let firstProblems = await store.captureProblems()
    XCTAssertTrue(first.isEmpty)
    XCTAssertTrue(firstProblems.contains(BackendCloudSigningStore.waitingForOK))
    XCTAssertTrue(ops.attempts(for: 4, in: trusted).isEmpty)

    ops.setLockedSources([])
    let second = try await store.capture()
    let secondProblems = await store.captureProblems()
    XCTAssertEqual(second.map(\.recordId), ["identity/" + CloudSecretsCrypto.hash(Data([4]))])
    XCTAssertTrue(secondProblems.isEmpty)
    XCTAssertEqual(ops.attempts(for: 4, in: login), [false], "The earlier refusal stays remembered on login")
    XCTAssertEqual(ops.attempts(for: 4, in: trusted), [false])
  }

  func testAutomaticCaptureAfterInterruptedSyncSavesNovemberFromTheTrustedCopy() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let distribution = "/fixture/birch-signing.keychain-db"
    let november = "/fixture/orchard-signing-lab-20261112.keychain-db"
    let trusted = "/fixture/orchard-cloud-certs.keychain-db"
    let ops = RestrictedSigningExports([], withIssuer: 6,
      copies: [november: [6], trusted: [4, 6, 7], distribution: [4]],
      refusals: [november: errSecAuthFailed, distribution: errSecAuthFailed])
    let configured = BackendCloudSigningRoots.configured(home: f.base, environment: [:], operations: ops)
    let roots = BackendCloudSigningRoots {
      let snapshot = try configured.read()
      return .init(keychains: snapshot.keychains, provisioning: snapshot.provisioning, checkCurrent: {
        try snapshot.checkCurrent()
        if BackendCloudSigningStore.retryRequest != nil, !ops.attempts(for: 4, in: distribution).isEmpty {
          throw CloudFailure.versionChanged
        }
      })
    }
    XCTAssertEqual(try roots.read().keychains, [distribution, trusted, november])
    let store = BackendCloudSigningStore(dataRoot: try f.folder("A"), roots: roots,
      cipher: CloudReleasedCredentialsFixture.cipher(11), operations: ops, requireWriter: {})

    ops.setLockedSources([distribution, trusted])
    let early = try await store.capture()
    XCTAssertTrue(early.isEmpty)
    XCTAssertEqual(ops.attempts(for: 6, in: november), [false])

    ops.setLockedSources([november])
    do {
      _ = try await BackendCloudSigningStore.$retryRequest.withValue(.init()) { try await store.capture() }
      XCTFail("The manual capture should stop on the changed snapshot")
    } catch CloudFailure.versionChanged {}
    XCTAssertEqual(ops.attempts(for: 4, in: distribution), [false])
    XCTAssertTrue(ops.attempts(for: 6, in: trusted).isEmpty)

    let rows = try await store.capture()
    let problems = await store.captureProblems()
    XCTAssertEqual(rows.map(\.recordId).sorted(), [4, 6, 7].map { "identity/" + CloudSecretsCrypto.hash(Data([$0])) }.sorted())
    for leaf: UInt8 in [4, 6, 7] { XCTAssertEqual(ops.attempts(for: leaf, in: trusted), [false]) }
    XCTAssertEqual(ops.attempts(for: 4, in: distribution), [false])
    XCTAssertEqual(ops.attempts(for: 6, in: november), [false])
    XCTAssertEqual(problems, ["Signing certificates are waiting because the orchard-signing-lab-20261112 keychain is locked."])
  }

  func testSuppressedSigningFailuresKeepTheirActualCauseAcrossAutomaticCaptures() async throws {
    for invalidChain in [false, true] {
      let f = try CloudReleasedCredentialsFixture()
      defer { f.close() }
      let ops = RestrictedSigningExports([2], invalidChain: invalidChain)
      let store = try f.signing("A", source: ops.source, operations: ops)
      let expected = invalidChain
        ? BackendCloudSigningStore.exportProblem(CloudFailure.checksumMismatch)
        : BackendCloudSigningStore.exportProblem(BackendNativeSigningOwner.Failure.nativeStatus(errSecNotAvailable))
      for _ in 0..<2 {
        let rows = try await store.capture()
        let problems = await store.captureProblems()
        XCTAssertTrue(rows.isEmpty)
        XCTAssertEqual(problems, [expected])
      }
      XCTAssertEqual(ops.attempts(for: 2), [false])
    }
  }

  func testSyncNowRetriesEveryIdentityWithoutEverRequestingInteraction() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let ops = RestrictedSigningExports([1, 2, 3])
    let store = try f.signing("A", source: ops.source, operations: ops)
    _ = try await store.capture()
    let request = BackendCloudSigningStore.RetryRequest()
    for _ in 0..<2 {
      let rows = try await BackendCloudSigningStore.$retryRequest.withValue(request) { try await store.capture() }
      XCTAssertTrue(rows.isEmpty)
    }
    _ = try await store.capture()
    for id: UInt8 in [1, 2, 3] { XCTAssertEqual(ops.attempts(for: id), [false, false]) }
    _ = try await BackendCloudSigningStore.$retryRequest.withValue(.init()) { try await store.capture() }
    for id: UInt8 in [1, 2, 3] { XCTAssertEqual(ops.attempts(for: id), [false, false, false]) }
  }

  func testSyncNowRetriesDeniedLoginExportWithIssuerWithoutInteraction() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let ops = RestrictedSigningExports([3], withIssuer: 3)
    let store = try f.signing("A", source: ops.source, operations: ops)
    let expected = BackendCloudSigningStore.waitingForOK

    for _ in 0..<2 {
      let rows = try await BackendCloudSigningStore.$retryRequest.withValue(.init()) { try await store.capture() }
      let problems = await store.captureProblems()
      XCTAssertTrue(rows.isEmpty)
      XCTAssertEqual(problems, [expected])
    }
    XCTAssertEqual(ops.attempts(for: 3), [false, false])
  }

  func testFirstSyncReportsLockedKeychainsWithoutAskingAnywhere() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let ops = RestrictedSigningExports([3])
    ops.setLockedSources([ops.auxiliary, ops.secondAuxiliary])
    let store = BackendCloudSigningStore(dataRoot: try f.folder("A"), roots: .init {
      .init(keychains: [ops.auxiliary, ops.secondAuxiliary, ops.source])
    }, cipher: CloudReleasedCredentialsFixture.cipher(11), operations: ops, requireWriter: {})

    let first = try await BackendCloudSigningStore.$retryRequest.withValue(.init()) { try await store.capture() }
    XCTAssertEqual(first.count, 0)
    XCTAssertEqual(ops.attempts(for: 3), [false])
    XCTAssertTrue(ops.auxiliaryAttempts.isEmpty)
    let locked = await store.captureProblems()
    XCTAssertEqual(locked, [BackendCloudSigningStore.exportProblem(BackendNativeSigningOwner.Failure.nativeStatus(errSecNotAvailable)),
      "Signing certificates are waiting because these keychains are locked: orchard-build, orchard-signing."])

    ops.setLockedSources([])
    let second = try await BackendCloudSigningStore.$retryRequest.withValue(.init()) { try await store.capture() }
    XCTAssertEqual(second.count, 1)
    XCTAssertEqual(ops.attempts(for: 3), [false, false], "An explicit retry stays quiet")
    XCTAssertEqual(ops.auxiliaryAttempts, [false, false])
    let problems = await store.captureProblems()
    XCTAssertEqual(problems, [BackendCloudSigningStore.exportProblem(BackendNativeSigningOwner.Failure.nativeStatus(errSecNotAvailable))])
  }

  func testAuthorizationFailureWaitsForOKWithoutRepeatingTheNativeRequest() async throws {
    for status in [errSecAuthFailed, errSecInteractionNotAllowed, OSStatus(truncatingIfNeeded: CSSMERR_CSP_OPERATION_AUTH_DENIED)] {
      let f = try CloudReleasedCredentialsFixture(), source = try f.nativeSource()
      defer { source.close(); f.close() }
      let ops = DenyingSigningOperations(managed: f.base.appendingPathComponent("A/Signing/arrival-signing.keychain-db").path,
        denialStatus: status)
      let store = try f.signing("A", source: source.keychain.path, operations: ops)
      let first = try await store.capture(), second = try await store.capture()
      XCTAssertTrue(first.isEmpty && second.isEmpty)
      XCTAssertEqual(ops.exports, 1)
      let problems = await store.captureProblems()
      XCTAssertEqual(problems, [BackendCloudSigningStore.waitingForOK])
      _ = try await BackendCloudSigningStore.$retryRequest.withValue(.init()) { try await store.capture() }
      XCTAssertEqual(ops.exports, 2)
    }
  }
  func testPublicKeyAttributesConfirmAssociationWithoutDerivingAPublicKey() {
    let key: [String: Any] = [kSecAttrApplicationLabel as String: Data([1, 2, 3]),
      kSecAttrKeyType as String: kSecAttrKeyTypeRSA as String, kSecAttrKeySizeInBits as String: NSNumber(value: 2048)]
    XCTAssertTrue(BackendNativeSigningOwner.SecurityOperations.matchingKeyAttributes(key, key))
    for (field, value) in [(kSecAttrApplicationLabel as String, Data([4, 5, 6]) as Any),
                           (kSecAttrKeyType as String, kSecAttrKeyTypeECSECPrimeRandom as Any),
                           (kSecAttrKeySizeInBits as String, NSNumber(value: 4096) as Any)] {
      var other = key
      other[field] = value
      XCTAssertFalse(BackendNativeSigningOwner.SecurityOperations.matchingKeyAttributes(key, other))
      other[field] = nil
      XCTAssertFalse(BackendNativeSigningOwner.SecurityOperations.matchingKeyAttributes(key, other))
    }
    XCTAssertFalse(BackendNativeSigningOwner.SecurityOperations.matchingKeyAttributes([:], [:]))
  }

  func testLegacyInteractiveFlagStillExportsIssuerChainQuietlyWithoutChangingSource() throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let source = try f.nativeSource(withIssuer: true)
    defer { source.close() }
    XCTAssertEqual(source.chainDER.count, 2)

    var keychain: SecKeychain?
    XCTAssertEqual(SecKeychainOpen(source.keychain.path, &keychain), errSecSuccess)
    let query: [String: Any] = [kSecClass as String: kSecClassIdentity,
      kSecMatchSearchList as String: [try XCTUnwrap(keychain)],
      kSecReturnRef as String: true, kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail]
    var result: CFTypeRef?
    XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
    let ref = try XCTUnwrap(result)
    XCTAssertEqual(CFGetTypeID(ref), SecIdentityGetTypeID())
    let identity = BackendNativeSigningOwner.LogicalIdentity(source: source.keychain.path,
      certificateDER: source.der, chainDER: source.chainDER, purpose: .codeSigning)

    let before = try source.native.inspect(at: source.keychain.path)
    let searchList = try source.native.sourceKeychains()
    let exported = try source.native.export(identity, password: source.password, allowInteraction: true)
    let readback = try source.native.inspectExport(exported, password: source.password)
    XCTAssertEqual(readback.identityCertificateDER, [source.der])
    XCTAssertEqual(readback.chainDER, source.chainDER)
    let after = try source.native.inspect(at: source.keychain.path)
    XCTAssertEqual(Set(after.certificateDER), Set(before.certificateDER))
    XCTAssertEqual(after.identityCertificateDER, before.identityCertificateDER)
    XCTAssertEqual(try source.native.sourceKeychains(), searchList)
  }

  func testScratchIssuerIdentityWhoseAccessExcludesTheAppRefusesWithoutAWindow() throws {
    let f = try CloudReleasedCredentialsFixture(), source = try f.nativeSource(withIssuer: true)
    defer { source.close(); f.close() }
    let before = try source.native.sourceKeychains()
    let path = try f.folder("restricted/Signing").appendingPathComponent("arrival-signing.keychain-db")
    let native = BackendNativeSigningOwner.SecurityOperations(managedDestination: path.path)
    try native.createIsolated(at: path.path, password: source.password)
    defer { CloudReleasedCredentialsFixture.removeKeychain(path) }
    try native.unlock(at: path.path, password: source.password)
    var chain: SecKeychain?
    XCTAssertEqual(SecKeychainOpen(path.path, &chain), errSecSuccess)
    var trusted: SecTrustedApplication?
    XCTAssertEqual(SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &trusted), errSecSuccess)
    var restricted: SecAccess?
    XCTAssertEqual(SecAccessCreate("Scratch signing permission" as CFString,
      [try XCTUnwrap(trusted)] as CFArray, &restricted), errSecSuccess)
    var previous = DarwinBoolean(false)
    XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&previous), errSecSuccess)
    XCTAssertEqual(SecKeychainSetUserInteractionAllowed(false), errSecSuccess)
    defer { SecKeychainSetUserInteractionAllowed(previous.boolValue) }
    // Set the scratch key's restrictive permission when importing it. Changing an existing
    // key's permission can itself require a window, so that is deliberately not attempted.
    let options: [String: Any] = [kSecImportExportPassphrase as String: String(decoding: source.password, as: UTF8.self),
      kSecImportExportKeychain as String: try XCTUnwrap(chain), kSecImportExportAccess as String: try XCTUnwrap(restricted)]
    let bytes = try Data(contentsOf: source.keychain.deletingLastPathComponent().appendingPathComponent("identity.p12"))
    var imported: CFArray?
    XCTAssertEqual(SecPKCS12Import(bytes as CFData, options as CFDictionary, &imported), errSecSuccess)
    let candidate = BackendNativeSigningOwner.LogicalIdentity(source: path.path,
      certificateDER: source.der, chainDER: source.chainDER, purpose: .codeSigning)
    XCTAssertThrowsError(try native.export(candidate, password: source.password, allowInteraction: true)) { error in
      XCTAssertTrue(BackendCloudSigningStore.refusal(error), "A protected OS permission remains a refusal")
    }
    XCTAssertEqual(try source.native.sourceKeychains(), before)
  }

  func testSigningProblemsSayWhenAKeyIsMissingOrCannotTravel() {
    XCTAssertTrue(BackendCloudSigningStore.exportProblem(BackendNativeSigningOwner.Failure.nativeStatus(errSecNotAvailable)).contains("keychain is unavailable"))
    XCTAssertTrue(BackendCloudSigningStore.exportProblem(CloudFailure.checksumMismatch).contains("certificate chain"))
    XCTAssertEqual(BackendCloudSigningStore.exportProblem(BackendNativeSigningOwner.Failure.missingPrivateKey),
      BackendCloudSigningStore.missingPrivateKey)
    XCTAssertEqual(BackendCloudSigningStore.exportProblem(BackendNativeSigningOwner.Failure.nonExportablePrivateKey),
      BackendCloudSigningStore.nonExportablePrivateKey)
    XCTAssertFalse(BackendCloudSigningStore.exportProblem(BackendNativeSigningOwner.Failure.changed).contains("Failure"))
  }

  /// An allowed export is saved immediately so a failure listing a later keychain does not cause another password prompt.
  func testAnAllowedExportIsKeptWhenALaterStepOfTheLookFails() async throws {
    let f = try CloudReleasedCredentialsFixture(), source = try f.nativeSource()
    defer {
      source.close()
      f.close()
    }
    let ops = LaterFailureSigningOperations(managed: f.base.appendingPathComponent("A/Signing/arrival-signing.keychain-db").path)
    let store = BackendCloudSigningStore(dataRoot: try f.folder("A"), roots: .init {
      .init(keychains: [source.keychain.path, LaterFailureSigningOperations.second])
    }, cipher: CloudReleasedCredentialsFixture.cipher(11), operations: ops, requireWriter: {})
    do { _ = try await store.capture(); XCTFail("the second keychain cannot be listed in this look") } catch {}
    XCTAssertEqual(ops.exports, 1)
    ops.failSecond = false
    let rows = try await store.capture()
    XCTAssertEqual(ops.exports, 1, "an export he allowed is never asked for again")
    XCTAssertEqual(rows.count, 1)
  }

  /// r12-keys-save (15 Dec 2026): one identity whose export fails (not his "Deny") failed the whole signing source at every
  /// look since 12 Dec. It now waits alone and is tried again at the next look; the other identity is saved, as without it.
  func testOneIdentityThatCannotBeExportedWaitsAloneAndTheOthersAreSaved() async throws {
    let f = try CloudReleasedCredentialsFixture(), source = try f.nativeSource()
    defer {
      source.close()
      f.close()
    }
    let ops = UnmatchedFirstSigningOperations(managed: f.base.appendingPathComponent("A/Signing/arrival-signing.keychain-db").path)
    let store = try f.signing("A", source: source.keychain.path, operations: ops)
    let rows = try await store.capture()   // before: threw BackendNativeSigningOwner.Failure.changed ("system error Failure 2")
    let plain = try await f.signing("B", source: source.keychain.path).capture()
    XCTAssertEqual(rows.count, 1)
    XCTAssertEqual(rows.map(\.recordId), plain.map(\.recordId))
    XCTAssertEqual(ops.failed, 1)
    let problems = await store.captureProblems()
    XCTAssertEqual(problems, [BackendCloudSigningStore.exportProblem(BackendNativeSigningOwner.Failure.changed)])
    // Not remembered as refused: the next look tries it again.
    _ = try await store.capture()
    XCTAssertEqual(ops.failed, 2)
  }

  /// Review 7D S4: after "Deny" the next pass (the 10-minute look) asks nothing and the row says it waits for his OK;
  /// "Sync now" asks once more and the identity then travels.
  func testDenyThenNoPromptWithinTheNextPassUntilSyncNow() async throws {
    let f = try CloudReleasedCredentialsFixture(), source = try f.nativeSource()
    defer {
      source.close()
      f.close()
    }
    let managed = f.base.appendingPathComponent("A/Signing/arrival-signing.keychain-db").path
    let ops = DenyingSigningOperations(managed: managed)
    let store = try f.signing("A", source: source.keychain.path, operations: ops)
    let clock = ReleasedSigningClock()
    let owner = store.deleteRuleStore(stateRoot: try f.folder("A/project-secret-files"), gate: { true },
      macName: { _ in nil }, serviceClock: { clock.now() }, now: { clock.now() })
    await owner.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 1, count: 32)), local: SymmetricKey(data: Data(repeating: 2, count: 32))))
    let reporting: any CloudSecretsCaptureReporting = owner
    let denied = try await owner.capture()
    XCTAssertTrue(denied.isEmpty)
    XCTAssertEqual(ops.exports, 1)
    var problems = await reporting.captureProblems()
    XCTAssertEqual(problems, [BackendCloudSigningStore.waitingForOK])
    let nextPass = try await owner.capture()
    XCTAssertTrue(nextPass.isEmpty)
    XCTAssertEqual(ops.exports, 1, "After Deny the next pass must not ask again")
    problems = await reporting.captureProblems()
    XCTAssertEqual(problems, [BackendCloudSigningStore.waitingForOK])
    ops.deny = false
    let allowed = try await BackendCloudSigningStore.$retryRequest.withValue(.init()) { try await owner.capture() }
    XCTAssertEqual(ops.exports, 2)
    XCTAssertEqual(allowed.count, 1)
    problems = await reporting.captureProblems()
    XCTAssertTrue(problems.isEmpty)
  }

  func testExportIsStableAndRemovalOnlyTouchesTheAppCopy() async throws {
    let f = try CloudReleasedCredentialsFixture(), source = try f.nativeSource()
    defer {
      source.close()
      f.close()
    }
    let a = try f.signing("A", source: source.keychain.path), b = try f.signing("B")
    defer { CloudReleasedCredentialsFixture.removeKeychain(b.keychain) }
    let first = try await a.capture(), second = try await a.capture()
    XCTAssertTrue(!first.isEmpty && first == second, "Export salts must not invent a new logical revision")
    let record = try XCTUnwrap(first.first)
    let applied = try await b.merge(record)
    XCTAssertEqual(applied, .applied)
    let repeated = try await b.merge(record)
    XCTAssertEqual(repeated, .alreadyPresent)
    var chain: SecKeychain?
    XCTAssertEqual(SecKeychainOpen(b.keychain.path, &chain), errSecSuccess)
    let query: [String: Any] = [kSecClass as String: kSecClassIdentity, kSecMatchSearchList as String: [try XCTUnwrap(chain)],
      kSecReturnRef as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
    var reference: CFTypeRef?
    XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &reference), errSecSuccess)
    let identity = unsafeBitCast(try XCTUnwrap(reference), to: SecIdentity.self)
    var privateKey: SecKey?
    XCTAssertEqual(SecIdentityCopyPrivateKey(identity, &privateKey), errSecSuccess)
    let signingKey = try XCTUnwrap(privateKey)
    let message = Data("synthetic signing check".utf8)
    let signature = try XCTUnwrap(SecKeyCreateSignature(signingKey, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, nil))
    let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(signingKey))
    XCTAssertTrue(SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, signature, nil))
    let removed = try await b.removeCompared(record)
    XCTAssertTrue(removed)
    let sourceState = try source.native.inspect(at: source.keychain.path)
    XCTAssertTrue(sourceState.identityCertificateDER.contains(source.der), "The external source must remain intact")
    let destination = try BackendNativeSigningOwner.SecurityOperations(managedDestination: b.keychain.path).inspect(at: b.keychain.path)
    XCTAssertFalse(destination.identityCertificateDER.contains(source.der))
  }

  func testIndependentPKCS12ExportsUseTheExistingEverywhereDeleteRule() async throws {
    let f = try CloudReleasedCredentialsFixture(), source = try f.nativeSource()
    defer {
      source.close()
      f.close()
    }
    let aStore = try f.signing("A", source: source.keychain.path), cStore = try f.signing("C", source: source.keychain.path)
    let clock = ReleasedSigningClock()
    defer { CloudReleasedCredentialsFixture.removeKeychain(cStore.keychain) }
    func owner(_ store: BackendCloudSigningStore, _ name: String) throws -> BackendProjectSecretFilesSavedDeleteOwner {
      store.deleteRuleStore(stateRoot: try f.folder(name + "/project-secret-files"), gate: { true },
        macName: { _ in nil }, serviceClock: { clock.now() }, now: { clock.now() })
    }
    let a = try owner(aStore, "A"), c = try owner(cStore, "C")
    await a.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 1, count: 32)), local: SymmetricKey(data: Data(repeating: 2, count: 32))))
    await c.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 1, count: 32)), local: SymmetricKey(data: Data(repeating: 3, count: 32))))
    let first = try await a.capture(), independent = try await c.capture()
    let aRecord = try XCTUnwrap(first.first), cRecord = try XCTUnwrap(independent.first)
    XCTAssertEqual(aRecord.recordId, cRecord.recordId)
    XCTAssertFalse(aRecord == cRecord, "Independent protected exports must exercise different PKCS12 salt/password bytes")
    _ = try await cStore.merge(cRecord)
    let items = try await a.items()
    _ = try await a.deleteItems(items, scope: .everywhere, by: .init(by: .person,
      mac: "A", macName: "Source Mac A", at: CloudSecretsFixtureServer.now, group: UUID().uuidString.lowercased()))
    let removals = try await a.captureRemovals()
    let removal = try XCTUnwrap(removals.first)
    let removed = try await c.mergeRemoval(removal)
    XCTAssertEqual(removed, .applied)
    let suppressed = try await c.capture()
    XCTAssertTrue(suppressed.isEmpty)
    clock.advance(31 * 86_400_000)
    let expired = try await c.binGroups()
    XCTAssertTrue(expired.isEmpty)
    let stillSuppressed = try await c.capture()
    XCTAssertTrue(stillSuppressed.isEmpty, "Expiring the existing Bin must not re-export an unchanged external identity")
    let managed = try BackendNativeSigningOwner.SecurityOperations(managedDestination: cStore.keychain.path).inspect(at: cStore.keychain.path)
    XCTAssertFalse(managed.identityCertificateDER.contains(source.der))
    let external = try source.native.inspect(at: source.keychain.path)
    XCTAssertTrue(external.identityCertificateDER.contains(source.der))
  }

  func testProvisioningProfileArrivesAsExactPrivateAppCopy() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let profiles = try f.folder("profiles")
    let bytes = Data("synthetic-provisioning-profile".utf8)
    try bytes.write(to: profiles.appendingPathComponent("fixture.mobileprovision"))
    let a = BackendCloudSigningStore(dataRoot: try f.folder("A"), roots: .init { .init(keychains: [], provisioning: [profiles]) },
      cipher: CloudReleasedCredentialsFixture.cipher(1), requireWriter: {})
    let b = try f.signing("B")
    let captured = try await a.capture()
    let row = try XCTUnwrap(captured.first)
    let applied = try await b.merge(row)
    XCTAssertEqual(applied, .applied)
    let copies = try FileManager.default.contentsOfDirectory(at: b.root, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "mobileprovision" }
    let copy = try XCTUnwrap(copies.first)
    XCTAssertEqual(try Data(contentsOf: copy), bytes)
    let attributes = try FileManager.default.attributesOfItem(atPath: copy.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    let removed = try await b.removeCompared(row)
    XCTAssertTrue(removed)
    XCTAssertEqual(try Data(contentsOf: profiles.appendingPathComponent("fixture.mobileprovision")), bytes)
  }

  func testUnreadableVaultAndMissingPasswordNeverOverwriteAKeychain() async throws {
    let f = try CloudReleasedCredentialsFixture(), source = try f.nativeSource()
    defer {
      source.close()
      f.close()
    }
    let a = try f.signing("A", source: source.keychain.path), b = try f.signing("B")
    let captured = try await a.capture()
    let row = try XCTUnwrap(captured.first)
    try FileManager.default.createDirectory(at: b.root, withIntermediateDirectories: true)
    let sentinel = Data("synthetic-unowned-keychain-file".utf8)
    try sentinel.write(to: b.keychain)
    do { _ = try await b.merge(row); XCTFail("An existing keychain without its password must wait") } catch {}
    XCTAssertEqual(try Data(contentsOf: b.keychain), sentinel)
    let damaged = Data("unreadable-vault".utf8)
    try damaged.write(to: b.vault)
    do { _ = try await b.capture(); XCTFail("Unreadable custody must fail capture") } catch {}
    XCTAssertEqual(try Data(contentsOf: b.vault), damaged)
    XCTAssertEqual(try Data(contentsOf: b.keychain), sentinel)
    try FileManager.default.removeItem(at: b.vault)
    try FileManager.default.removeItem(at: b.keychain)
    try FileManager.default.createSymbolicLink(at: b.keychain, withDestinationURL: source.keychain)
    do { _ = try await b.merge(row); XCTFail("A substituted destination must never receive an import") } catch {}
    let external = try source.native.inspect(at: source.keychain.path)
    XCTAssertTrue(external.identityCertificateDER.contains(source.der))
  }

  func testUnclassifiedIdentityTravelsAsUnchangedProtectedPKCS12() async throws {
    let f = try CloudReleasedCredentialsFixture(), source = try f.nativeSource(codeSigning: false)
    defer {
      source.close()
      f.close()
    }
    let a = try f.signing("A", source: source.keychain.path), b = try f.signing("B")
    let rows = try await a.capture()
    let row = try XCTUnwrap(rows.first)
    let value = try BackendCloudSecretsRecords.decode(BackendCloudSigningStore.Value.self, row, source: "signing", domain: .app)
    XCTAssertEqual(value.kind, .protectedIdentity)
    let result = try await b.merge(row)
    XCTAssertEqual(result, .applied)
    XCTAssertFalse(FileManager.default.fileExists(atPath: b.keychain.path))
    let copies = try FileManager.default.contentsOfDirectory(at: b.root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "p12" }
    let copy = try XCTUnwrap(copies.first)
    XCTAssertTrue(try Data(contentsOf: copy) == value.bytes, "The protected original must not be recoded")
    let inspection = try source.native.inspectExport(Data(contentsOf: copy), password: value.password)
    XCTAssertTrue(inspection.identityCertificateDER == [source.der])
    let removed = try await b.removeCompared(row)
    XCTAssertTrue(removed)
    let external = try source.native.inspect(at: source.keychain.path)
    XCTAssertTrue(external.identityCertificateDER.contains(source.der))
  }

  func testAChangedRootConfigurationFailsCaptureRatherThanClaimingAnEmptyInventory() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let root = try f.folder("A")
    let store = BackendCloudSigningStore(dataRoot: root, roots: .init {
      .init(keychains: [], checkCurrent: { throw CloudFailure.versionChanged })
    }, cipher: CloudReleasedCredentialsFixture.cipher(1), requireWriter: {})
    do { _ = try await store.capture(); XCTFail("A stale configured-root cut must wait") }
    catch CloudFailure.versionChanged {}
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.vault.path))
  }

  func testConfiguredRootsRecheckSearchListAndExplicitBuildKeychain() throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let native = BackendNativeSigningOwner.SecurityOperations()
    let explicit = try f.folder("explicit").appendingPathComponent("build.keychain-db").path
    let roots = BackendCloudSigningRoots.configured(home: f.base, environment: ["TD_SIGNING_KEYCHAIN": explicit], operations: native)
    let snapshot = try roots.read()
    XCTAssertEqual(Set(snapshot.keychains), Set(try native.sourceKeychains() + [explicit]))
    XCTAssertEqual(snapshot.provisioning.count, 2)
    try snapshot.checkCurrent()
  }
}
