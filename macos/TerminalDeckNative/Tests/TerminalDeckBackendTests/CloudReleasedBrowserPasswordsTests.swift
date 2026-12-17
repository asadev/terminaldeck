import CryptoKit
import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

private final class ReleasedPasswordProfileRoutes: @unchecked Sendable {
  private let lock = NSLock()
  private var stores: [BackendCloudBrowserPasswordStore] = []
  func put(_ stores: [BackendCloudBrowserPasswordStore]) { lock.withLock { self.stores = stores } }
  func inventory() -> BackendCloudBrowserPasswordsDomain.Inventory { lock.withLock { .init(stores: stores, complete: true) } }
}

final class CloudReleasedBrowserPasswordsTests: XCTestCase, @unchecked Sendable {
  func testReleasedComparedWriterKeepsANewerSaveAndSignalsItsOwnRemoval() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let owner = try f.browser("A", seed: 31)
    let login = BackendCloudBrowserPassword(profileId: "default", origin: "https://synthetic.example.test",
      username: "synthetic-user", password: "synthetic-value", updatedAt: 1234)
    _ = try await owner.cloudMerge(login)
    let newer = BackendCloudBrowserPassword(profileId: login.profileId, origin: login.origin, username: login.username,
      password: login.password, updatedAt: login.updatedAt + 1)
    let refused = try await owner.cloudRemoveCompared(newer)
    XCTAssertFalse(refused)
    let before = try await owner.cloudExport(profileID: "default")
    XCTAssertTrue(before == [login])
    let changes = await owner.arrivalChanges()
    var iterator = changes.makeAsyncIterator()
    let removed = try await owner.cloudRemoveCompared(login)
    XCTAssertTrue(removed)
    let signal = await iterator.next()
    XCTAssertNotNil(signal)
    let after = try await owner.cloudExport(profileID: "default")
    XCTAssertTrue(after.isEmpty)
    await owner.close()
    let reopened = try f.browser("A", seed: 31)
    let disk = try await reopened.cloudExport(profileID: "default")
    XCTAssertTrue(disk.isEmpty)
  }
  @MainActor
  func testALoginWaitsForItsProfileThenArrivesFromTheSameReleasedFeed() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let profile = "22222222-2222-4222-8222-222222222222"
    let source = try f.browser("A", seed: 21, profiles: [profile]), destination = try f.browser("B", seed: 22, profiles: [profile])
    let login = BackendCloudBrowserPassword(profileId: profile, origin: "https://synthetic.example.test",
      username: "synthetic-user", password: "synthetic-value", updatedAt: 1234)
    _ = try await source.cloudMerge(login)
    let aStore = BackendCloudBrowserPasswordsDomain(stores: [BackendCloudBrowserPasswordStore(
      sourceId: BackendCloudBrowserPasswordsDomain.source, profileId: profile, store: source)])
    let routes = ReleasedPasswordProfileRoutes()
    let bStore = BackendCloudBrowserPasswordsDomain(inventory: { routes.inventory() })
    let server = CloudSecretsFixtureServer(), feed = CloudUpgradeFixtureService(device: "fixture")
    let a = try await f.mac("A", server: server, feed: feed, stores: [aStore])
    await feed.switchDevice(a.client.device.deviceId)
    await a.graph.catchUp()
    _ = try await a.engine.flush()
    let b = try await f.mac("B", server: server, feed: feed, stores: [bStore])
    try await CloudReleasedCredentialsFixture.signInB(b, with: a, feed: feed)
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.file.path))
    routes.put([BackendCloudBrowserPasswordStore(sourceId: BackendCloudBrowserPasswordsDomain.source,
      profileId: profile, store: destination)])
    _ = try await b.engine.pull()
    let arrived = try await destination.cloudExport(profileID: profile)
    XCTAssertTrue(arrived == [login], "The first password pack must remain recoverable until its profile arrives")
    await a.graph.seal()
    await b.graph.seal()
  }

  func testARemovalReceivedBeforeItsProfileStillPreventsTheOldLoginReturning() async throws {
    let f = try CloudReleasedCredentialsFixture()
    defer { f.close() }
    let profile = "22222222-2222-4222-8222-222222222222"
    let source = try f.browser("A", seed: 21, profiles: [profile]), destination = try f.browser("B", seed: 22, profiles: [profile])
    let login = BackendCloudBrowserPassword(profileId: profile, origin: "https://synthetic.example.test",
      username: "synthetic-user", password: "synthetic-value", updatedAt: 1234)
    _ = try await source.cloudMerge(login)
    let sourceRouter = BackendCloudBrowserPasswordsDomain(stores: [BackendCloudBrowserPasswordStore(
      sourceId: BackendCloudBrowserPasswordsDomain.source, profileId: profile, store: source)])
    let routes = ReleasedPasswordProfileRoutes()
    let destinationRouter = BackendCloudBrowserPasswordsDomain(inventory: { routes.inventory() })
    func owner(_ router: BackendCloudBrowserPasswordsDomain, _ passwords: BackendBrowserPasswords, _ name: String) throws -> BackendProjectSecretFilesSavedDeleteOwner {
      router.deleteRuleStore(stateRoot: try f.folder(name + "/project-secret-files"), gate: { true },
        removeCompared: { try await passwords.cloudRemoveCompared($0) },
        serviceClock: { CloudSecretsFixtureServer.now }, now: { CloudSecretsFixtureServer.now })
    }
    let a = try owner(sourceRouter, source, "A"), b = try owner(destinationRouter, destination, "B")
    await a.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 1, count: 32)), local: SymmetricKey(data: Data(repeating: 2, count: 32))))
    await b.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 1, count: 32)), local: SymmetricKey(data: Data(repeating: 3, count: 32))))
    let records = try await a.capture()
    let original = try XCTUnwrap(records.first)
    let items = try await a.items()
    _ = try await a.deleteItems(items, scope: .everywhere, by: .init(by: .person,
      mac: "A", macName: "Source Mac A", at: CloudSecretsFixtureServer.now, group: UUID().uuidString.lowercased()))
    let removals = try await a.captureRemovals()
    let removal = try XCTUnwrap(removals.first)
    let outcome = try await b.mergeRemoval(removal)
    XCTAssertEqual(outcome, .applied)
    routes.put([BackendCloudBrowserPasswordStore(sourceId: BackendCloudBrowserPasswordsDomain.source,
      profileId: profile, store: destination)])
    _ = try await b.merge(original)
    let after = try await destination.cloudExport(profileID: profile)
    XCTAssertTrue(after.isEmpty)
    let bins = try await b.binGroups()
    XCTAssertEqual(bins.count, 1)
  }

}
