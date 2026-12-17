import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

@MainActor
final class CloudReleasedCredentialsTravelTests: XCTestCase {
  func testBrowserPasswordsArriveOnCleanMacThroughReleasedSignInCatchUp() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let aLogins = try f.browser("A", seed: 21), bLogins = try f.browser("B", seed: 22)
    let login = BackendCloudBrowserPassword(profileId: "default", origin: "https://synthetic.example.test",
      username: "synthetic-user", password: "synthetic-browser-value", updatedAt: 1234)
    _ = try await aLogins.cloudMerge(login)
    func owner(_ passwords: BackendBrowserPasswords, _ name: String) throws -> BackendProjectSecretFilesSavedDeleteOwner {
      BackendCloudBrowserPasswordsDomain(stores: [BackendCloudBrowserPasswordStore(
        sourceId: BackendCloudBrowserPasswordsDomain.source, profileId: "default", store: passwords)])
        .deleteRuleStore(stateRoot: try f.folder(name + "/project-secret-files"), gate: { true },
          removeCompared: { try await passwords.cloudRemoveCompared($0) },
          serviceClock: { CloudSecretsFixtureServer.now }, now: { CloudSecretsFixtureServer.now })
    }
    let server = CloudSecretsFixtureServer(), feed = CloudUpgradeFixtureService(device: "fixture")
    let a = try await f.mac("A", server: server, feed: feed, stores: [owner(aLogins, "A")])
    await feed.switchDevice(a.client.device.deviceId)
    await a.graph.catchUp()
    _ = try await a.engine.flush()
    let uploaded = await feed.segmentCount()
    XCTAssertGreaterThan(uploaded, 0)
    let b = try await f.mac("B", server: server, feed: feed, stores: [owner(bLogins, "B")])
    XCTAssertFalse(FileManager.default.fileExists(atPath: bLogins.file.path))
    try await CloudReleasedCredentialsFixture.signInB(b, with: a, feed: feed)
    let restored = try await bLogins.cloudExport(profileID: "default")
    XCTAssertTrue(restored == [login], "The actual destination login must match")
    let bytes = try Data(contentsOf: bLogins.file)
    XCTAssertNil(bytes.range(of: Data(login.password.utf8)))
    XCTAssertNotEqual(bytes, try Data(contentsOf: aLogins.file))
    await bLogins.close()
    let reopened = try f.browser("B", seed: 22)
    let diskLogins = try await reopened.cloudExport(profileID: "default")
    XCTAssertTrue(diskLogins == [login], "B must reopen its own encrypted disk copy")
    let requests = await server.requestSignatures.count, approvals = await server.usedApprovals.count
    XCTAssertEqual(requests, 1)
    XCTAssertEqual(approvals, 1)
    await a.graph.seal()
    await b.graph.seal()
  }

  func testSigningIdentityArrivesOnCleanMacThroughReleasedSignInCatchUp() async throws {
    let f = try CloudReleasedCredentialsFixture()
    let source = try f.nativeSource()
    let sourceList = try source.native.sourceKeychains()
    defer {
      source.close()
      f.close()
    }
    let aSigning = try f.signing("A", source: source.keychain.path), bSigning = try f.signing("B")
    defer { CloudReleasedCredentialsFixture.removeKeychain(bSigning.keychain) }
    let aOwner = aSigning.deleteRuleStore(stateRoot: try f.folder("A/project-secret-files"), gate: { true },
      macName: { _ in nil }, serviceClock: { CloudSecretsFixtureServer.now }, now: { CloudSecretsFixtureServer.now })
    let bOwner = bSigning.deleteRuleStore(stateRoot: try f.folder("B/project-secret-files"), gate: { true },
      macName: { _ in nil }, serviceClock: { CloudSecretsFixtureServer.now }, now: { CloudSecretsFixtureServer.now })
    let server = CloudSecretsFixtureServer(), feed = CloudUpgradeFixtureService(device: "fixture")
    let a = try await f.mac("A", server: server, feed: feed, stores: [aOwner])
    await feed.switchDevice(a.client.device.deviceId)
    await a.graph.catchUp()
    _ = try await a.engine.flush()
    let uploaded = await feed.segmentCount()
    XCTAssertGreaterThan(uploaded, 0)
    let b = try await f.mac("B", server: server, feed: feed, stores: [bOwner])
    XCTAssertFalse(FileManager.default.fileExists(atPath: bSigning.keychain.path))
    try await CloudReleasedCredentialsFixture.signInB(b, with: a, feed: feed)
    XCTAssertTrue(FileManager.default.fileExists(atPath: bSigning.keychain.path))
    let nativeB = BackendNativeSigningOwner.SecurityOperations(managedDestination: bSigning.keychain.path)
    let attributes = try FileManager.default.attributesOfItem(atPath: bSigning.keychain.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    let inspection = try nativeB.inspect(at: bSigning.keychain.path)
    XCTAssertTrue(inspection.identityCertificateDER.contains(source.der), "Security must read the actual destination identity")
    let sourceAfter = try source.native.inspect(at: source.keychain.path)
    XCTAssertTrue(sourceAfter.identityCertificateDER.contains(source.der))
    XCTAssertEqual(try source.native.sourceKeychains(), sourceList)
    let encrypted = try Data(contentsOf: bSigning.vault)
    let records = try await aSigning.capture()
    let record = try XCTUnwrap(records.first)
    let value = try BackendCloudSecretsRecords.decode(BackendCloudSigningStore.Value.self, record, source: "signing", domain: .app)
    XCTAssertNil(encrypted.range(of: value.password))
    let reopened = try f.signing("B")
    let verified = try await reopened.verify(record, outcome: .applied)
    XCTAssertTrue(verified, "The destination must survive owner recreation")
    let items = try await bOwner.items()
    let item = try XCTUnwrap(items.first)
    _ = try await bOwner.deleteItems([item], scope: .everywhere, by: .init(by: .person,
      mac: b.client.device.deviceId, macName: "Clean Mac B", at: CloudSecretsFixtureServer.now, group: UUID().uuidString.lowercased()))
    await b.graph.syncNow()
    _ = try await b.engine.flush()
    _ = try await a.engine.pull()
    let removedFromA = try await aOwner.capture()
    XCTAssertTrue(removedFromA.isEmpty, "An unchanged external source must not resurrect a removed app copy")
    let sourceStillHere = try source.native.inspect(at: source.keychain.path)
    XCTAssertTrue(sourceStillHere.identityCertificateDER.contains(source.der))
    let managedAfter = try nativeB.inspect(at: bSigning.keychain.path)
    XCTAssertFalse(managedAfter.identityCertificateDER.contains(source.der))
    XCTAssertEqual(try source.native.sourceKeychains(), sourceList)
    await a.graph.seal()
    await b.graph.seal()
  }
}
