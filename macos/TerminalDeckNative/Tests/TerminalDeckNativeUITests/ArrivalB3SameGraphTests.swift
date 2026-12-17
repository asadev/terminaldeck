import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNative
@testable import TerminalDeckNativeCore

@MainActor
final class ArrivalB3SameGraphTests: XCTestCase {
  func testBrowserJoinsTheAlreadyCreatedGraphAndService() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let graph = fixture.graph
    let (raw, keeper) = fixture.browser()
    XCTAssertFalse(graph.sourceIds.contains(BackendCloudBrowserPasswordsDomain.source))
    try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime)
    XCTAssertTrue(graph === fixture.graph)
    XCTAssertTrue(graph.sourceIds.contains(keeper.sourceId))
    let owner = await graph.deleteOwner(sourceId: keeper.sourceId) as? BackendProjectSecretFilesSavedDeleteOwner
    XCTAssertTrue(owner === keeper)
    let rows = try await graph.service.exportLogical(source: keeper.sourceId)
    XCTAssertTrue(rows.isEmpty)
    let activations = await raw.activations
    XCTAssertEqual(activations, 1)
  }
  func testIdenticalInstanceAdmissionIsIdempotent() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let (raw, keeper) = fixture.browser()
    try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime)
    try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime)
    let registrations = await fixture.outbox.registrations[keeper.sourceId]
    let activations = await raw.activations
    XCTAssertEqual(registrations, 1)
    XCTAssertEqual(activations, 1)
    XCTAssertEqual(fixture.graph.sourceIds.filter { $0 == keeper.sourceId }.count, 1)
  }
  func testDifferentInstanceCannotClaimTheSameSource() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let (_, first) = fixture.browser(), (_, second) = fixture.browser()
    try await fixture.access.admitBrowser(first, lifetime: fixture.lifetime)
    do { try await fixture.access.admitBrowser(second, lifetime: fixture.lifetime); XCTFail("source collision") } catch {}
    let actual = await fixture.graph.deleteOwner(sourceId: first.sourceId) as? BackendProjectSecretFilesSavedDeleteOwner
    XCTAssertTrue(actual === first)
  }
  func testSealedGraphCannotAdmitOrReactivateAStore() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let (raw, keeper) = fixture.browser()
    await fixture.graph.seal()
    do { try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime); XCTFail("sealed graph") } catch {}
    let count = await raw.activations
    XCTAssertEqual(count, 0)
  }
  func testSealDuringRegistrationCannotExposeThePendingOwner() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let (_, keeper) = fixture.browser()
    let barrier = B3Barrier()
    await fixture.outbox.holdRegistration(barrier)
    let task = Task { try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime) }
    await barrier.waitForEntry()
    let sealing = Task { await fixture.graph.seal() }
    while !(await fixture.graph.isSealed()) { await Task.yield() }
    await barrier.release()
    await sealing.value
    do { try await task.value; XCTFail("seal while registering") } catch {}
    XCTAssertFalse(fixture.graph.sourceIds.contains(keeper.sourceId))
    let owner = await fixture.graph.deleteOwner(sourceId: keeper.sourceId)
    XCTAssertNil(owner)
    do { try await keeper.arrivalReady(); XCTFail("pending owner still active") } catch {}
  }
  func testAccountSwitchDuringAdmissionLeavesKnownSourcesIntact() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let before = fixture.graph.sourceIds
    let (_, keeper) = fixture.browser()
    let barrier = B3Barrier()
    await fixture.outbox.holdRegistration(barrier)
    let task = Task { try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime) }
    await barrier.waitForEntry(); fixture.lifetime.invalidate(); await barrier.release()
    do { try await task.value; XCTFail("account switched") } catch {}
    XCTAssertEqual(before, fixture.graph.sourceIds)
    do { try await keeper.arrivalReady(); XCTFail("old owner active") } catch {}
  }
  func testForeignLifetimeCannotReuseTheCachedAccountAccess() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    do {
      _ = try await fixture.graph.arrivalAccess(subject: B3Fixture.subject, deviceId: B3Fixture.device,
        custody: fixture.custody, lifetime: CloudArrivalWriteLifetime(), check: {}, root: { _ in fixture.root })
      XCTFail("foreign attachment cannot replace the graph's account")
    } catch {}
  }
  func testSourceObserverReceivesTheExistingSignalExactlyOnce() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let stream = try await fixture.graph.arrivalChanges()
    let received = B3Signals()
    let consumer = Task { for await source in stream { await received.append(source) } }
    await fixture.graph.sourceChanged("api")
    await fixture.graph.seal()
    await consumer.value
    let values = await received.values
    XCTAssertEqual(values, ["api"])
  }
  func testBrowserSignalFansIntoTheGraphWithoutAnotherRawObserver() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let (_, keeper) = fixture.browser()
    try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime)
    let stream = try await fixture.graph.arrivalChanges()
    let received = B3Signals()
    let consumer = Task {
      for await source in stream {
        await received.append(source)
        if source == keeper.sourceId { break }
      }
    }
    keeper.arrivalSourceChanged()
    await consumer.value
    let values = await received.values
    XCTAssertEqual(values, [keeper.sourceId])
    await fixture.graph.seal()
  }
  func testSealCancelsBrowserObservationAndClearsKeyActivation() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let (_, keeper) = fixture.browser()
    try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime)
    await fixture.graph.seal()
    keeper.arrivalSourceChanged()
    do { try await keeper.arrivalReady(); XCTFail("retired browser keys") } catch {}
    let keys = try await fixture.content.storeKeys(label: keeper.sourceId, epoch: 1)
    await keeper.use(keys: keys)
    do { try await keeper.arrivalReady(); XCTFail("sealed graph reactivation") } catch {}
  }
  func testConcurrentSameSourceCannotInstallTwoAdapters() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let (_, keeper) = fixture.browser()
    let barrier = B3Barrier()
    await fixture.outbox.holdRegistration(barrier)
    let first = Task { try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime) }
    await barrier.waitForEntry()
    do { try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime); XCTFail("overlapping admission") } catch {}
    await barrier.release()
    try await first.value
    let count = await fixture.outbox.registrations[keeper.sourceId]
    XCTAssertEqual(count, 1)
  }
  func testSnapshotCoverageUpdatesAfterAdmission() async throws {
    let fixture = try await B3Fixture.make()
    addTeardownBlock { await fixture.graph.seal(); try fixture.cleanup() }
    let (_, keeper) = fixture.browser()
    let before = fixture.graph.notSaved
    try await fixture.access.admitBrowser(keeper, lifetime: fixture.lifetime)
    let after = fixture.graph.notSaved
    XCTAssertEqual(before.count - after.count, 1)
    XCTAssertEqual(after, BackendCloudSecretsLean.notSaved(registered: Set(fixture.graph.sourceIds), githubExpected: true))
  }
}
actor B3Signals {
  private(set) var values: [String] = []
  func append(_ value: String) { values.append(value) }
}
