import CryptoKit
import Foundation
import Security
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

/// Two disk roots, actual logical stores and the released sync engine. Only the remote
/// service and Safe Storage keys are fixtures. Signing uses Security.framework throughout.
struct CloudReleasedCredentialsFixture {
  static let subject = CloudSubject(issuer: CloudWire.issuer, sub: CloudSecretsFixtureServer.sub)
  let base: URL
  init() throws {
    base = FileManager.default.temporaryDirectory.appendingPathComponent("td-released-credentials-" + UUID().uuidString.lowercased()).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
  }
  func folder(_ name: String) throws -> URL {
    let url = base.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }
  func close() { try? FileManager.default.removeItem(at: base) }
  static func cipher(_ seed: UInt8) -> BackendBrowserPasswordsCipher {
    let password = Data(repeating: seed, count: 32)
    return .init(available: { true }, decrypt: { try ChromiumSafeStorageCipher.decrypt($0, password: password) },
      encrypt: { text, _ in try ChromiumSafeStorageCipher.encrypt(text, password: password) })
  }
  func browser(_ name: String, seed: UInt8, profiles: Set<String> = ["default"]) throws -> BackendBrowserPasswords {
    try BackendBrowserPasswords(dataRoot: folder(name), cipher: Self.cipher(seed),
      host: .init(tab: { _ in nil }, fill: { _, _, _ in false }, copy: { _ in throw CloudFailure.unavailable }, reveal: { _ in throw CloudFailure.unavailable }),
      requireWriter: {}, requireProfile: { id in guard profiles.contains(id) else { throw CloudFailure.invalidRequest } })
  }
  func signing(_ name: String, source: String? = nil,
    operations: (any BackendNativeSigningOwner.Operations)? = nil,
    requireWriter: @escaping @Sendable () throws -> Void = {}) throws -> BackendCloudSigningStore {
    BackendCloudSigningStore(dataRoot: try folder(name), roots: .init { .init(keychains: source.map { [$0] } ?? []) },
      cipher: Self.cipher(name == "A" ? 11 : 12), operations: operations, requireWriter: requireWriter)
  }
  struct Source {
    let keychain: URL
    let native: BackendNativeSigningOwner.SecurityOperations
    let der: Data
    let password: Data
    let chainDER: [Data]
    func close() {
      var ref: SecKeychain?
      if SecKeychainOpen(keychain.path, &ref) == errSecSuccess, let ref { SecKeychainDelete(ref) }
    }
  }
  func nativeSource(codeSigning: Bool = true, withIssuer: Bool = false) throws -> Source {
    let directory = try folder("source/Signing")
    let keychain = directory.appendingPathComponent("arrival-signing.keychain-db")
    let native = BackendNativeSigningOwner.SecurityOperations(managedDestination: keychain.path)
    var returned = false
    defer { if !returned { Self.removeKeychain(keychain) } }
    let password = Data("synthetic-signing-export-value".utf8)
    let config = directory.appendingPathComponent("request.cnf")
    try Data("""
    [req]
    distinguished_name=dn
    x509_extensions=ext
    prompt=no
    [dn]
    CN=Terminal Test Synthetic Identity
    [ext]
    extendedKeyUsage=\(codeSigning ? "codeSigning" : "serverAuth")
    keyUsage=digitalSignature
    basicConstraints=critical,CA:FALSE
    """.utf8).write(to: config)
    let passwordFile = directory.appendingPathComponent("password")
    try password.write(to: passwordFile)
    func openssl(_ arguments: [String]) throws {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
      process.arguments = arguments
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else { throw CloudFailure.unavailable }
    }
    let key = directory.appendingPathComponent("key.pem"), certificate = directory.appendingPathComponent("certificate.pem")
    let p12 = directory.appendingPathComponent("identity.p12")
    var extraCertificates: [String] = []
    if withIssuer {
      let issuerKey = directory.appendingPathComponent("issuer-key.pem")
      let issuer = directory.appendingPathComponent("issuer.pem")
      let request = directory.appendingPathComponent("leaf.csr")
      try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", issuerKey.path, "-out", issuer.path,
        "-days", "1", "-subj", "/CN=Terminal Test Synthetic Issuer", "-addext", "basicConstraints=critical,CA:TRUE"])
      try openssl(["req", "-new", "-newkey", "rsa:2048", "-nodes", "-keyout", key.path, "-out", request.path,
        "-config", config.path])
      try openssl(["x509", "-req", "-in", request.path, "-CA", issuer.path, "-CAkey", issuerKey.path, "-CAcreateserial",
        "-out", certificate.path, "-days", "1", "-extfile", config.path, "-extensions", "ext"])
      extraCertificates = ["-certfile", issuer.path]
    } else {
      try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key.path, "-out", certificate.path,
        "-days", "1", "-config", config.path])
    }
    try openssl(["pkcs12", "-export", "-inkey", key.path, "-in", certificate.path, "-out", p12.path,
      "-passout", "file:" + passwordFile.path, "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1"] + extraCertificates)
    let bytes = try Data(contentsOf: p12)
    let inspection = try native.inspectExport(bytes, password: password)
    guard let der = inspection.identityCertificateDER.first else { throw CloudFailure.checksumMismatch }
    try native.createIsolated(at: keychain.path, password: password)
    try native.unlock(at: keychain.path, password: password)
    try native.importIdentity(bytes, at: keychain.path, password: password)
    returned = true
    return Source(keychain: keychain, native: native, der: der, password: password, chainDER: inspection.chainDER)
  }
  static func removeKeychain(_ path: URL) {
    var ref: SecKeychain?
    if SecKeychainOpen(path.path, &ref) == errSecSuccess, let ref { SecKeychainDelete(ref) }
  }
  struct Mac {
    let client: CloudSecretsFixtureClient
    let graph: BackendCloudSecretsGraph
    let engine: CloudSyncEngine
    let trust: AutoTrustBox
  }
  @MainActor
  func mac(_ name: String, server: CloudSecretsFixtureServer, feed: CloudUpgradeFixtureService,
    stores: [any CloudSecretsLogicalStore]) async throws -> Mac {
    let client = try await CloudSecretsFixtureClient(server: server)
    let trust = AutoTrustBox(on: true)
    let automatic = CloudSecretsAutoTrust(on: { trust.isOn() }, pinned: { trust.pinned($0) },
      answeredBefore: { trust.answeredBefore($0, $1) }, remember: { trust.remember($0, $1) })
    await client.coordinator.use(automatic: automatic)
    let db = try CloudSyncStore(root: folder(name + "/cloud"), subject: Self.subject)
    let brain = try CloudSyncContent(subject: Self.subject.sub, epoch: 1, keyProvider: { _ in Data(repeating: 9, count: 32) })
    let engine = try CloudSyncEngine(store: db, transport: feed, objects: feed, content: brain, budget: CloudSyncBudget(store: db),
      subject: Self.subject.sub, deviceId: client.device.deviceId, epoch: 1, brainDomains: [],
      secretsDomains: BackendCloudSecretsLean.domains(stores), secretsContent: client.content,
      signer: { payload in CloudSecretsCrypto.encode(try await client.keys.signDevicePayload(payload)) },
      verifySignature: { descriptor, origin in
        let registration = try await server.registration(origin)
        let key = try P256.Signing.PublicKey(x963Representation: CloudSecretsCrypto.x963(registration.signPublicJwk))
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: CloudSecretsCrypto.decode(descriptor.signature))
        let signed = try descriptor.syncSigningBytes(subject: Self.subject.sub)
        guard key.isValidSignature(signature, for: signed) else { throw CloudFailure.checksumMismatch }
      })
    let graph = try BackendCloudSecretsGraph(recovery: client.coordinator, content: client.content, policy: client.policy,
      local: client.local, deviceId: client.device.deviceId, outbox: engine, stores: stores,
      retainConflict: { _ in }, known: nil, restoreLocalStores: {}, turnsOnBySelf: true, deadAfter: 0, automatic: automatic,
      pause: { ms in if ms > 5_000 { try? await Task.sleep(for: .seconds(3600)) } })
    return Mac(client: client, graph: graph, engine: engine, trust: trust)
  }
  @MainActor
  static func signInB(_ b: Mac, with a: Mac, feed: CloudUpgradeFixtureService) async throws {
    a.trust.trust(b.client.device, name: "Clean Mac B")
    b.trust.trust(a.client.device, name: "Source Mac A")
    await feed.switchDevice(b.client.device.deviceId)
    // This is the released post-registration sign-in catch-up, with the ordinary signed
    // handover. No Arrival engine, catalog, task links or receipt chain exists in this test.
    await b.graph.catchUp()
    await a.graph.event(.init(v: 1, type: "approval", id: UUID().uuidString.lowercased(), payload: .init(.object([]))))
    await b.graph.event(.init(v: 1, type: "vault", id: UUID().uuidString.lowercased(), payload: .init(.object([]))))
    _ = try await b.engine.pull()
    let key = await b.client.local.value
    let displays = await b.client.ui.displays
    XCTAssertNotNil(key)
    XCTAssertTrue(displays.isEmpty)
  }
}
