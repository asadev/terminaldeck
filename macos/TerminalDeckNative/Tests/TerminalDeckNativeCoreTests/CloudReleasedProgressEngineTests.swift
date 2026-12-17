import Foundation
import Testing
@testable import TerminalDeckNativeCore

/// 27 Nov: no hand-made latch or side task. A read that changes its own owner while the engine waits for it is the
/// suspended read, so every test finishes by itself, and the time limit keeps a stuck one from holding the build area.
@Suite("Released progress reads — lazy, independent, account-owned", .serialized, .timeLimit(.minutes(1)))
struct CloudReleasedProgressEngineTests {
  // The engine accepts only an account id in UUID form (as the service issues it).
  private let subject = "11111111-1111-4111-8111-111111111111"
  private func engine(_ root: URL) throws -> CloudSyncEngine {
    let store = try CloudSyncStore(root: root, subject: .init(issuer: "https://identity.test", sub: subject))
    let server = try CloudSyncFixtureServer(root: root.appendingPathComponent("server"), device: UUID().uuidString.lowercased())
    let content = try CloudSyncContent(subject: subject, epoch: 1, keyProvider: { _ in Data(repeating: 3, count: 32) })
    return try CloudSyncEngine(store: store, transport: server, objects: server, content: content,
      budget: CloudSyncBudget(store: store), subject: subject, deviceId: UUID().uuidString.lowercased(), epoch: 1,
      brainDomains: [], signer: { _ in "fixture" }, verifySignature: { _, _ in })
  }
  private func scratch() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("released-progress-" + UUID().uuidString) }

  @Test func failedOwnerDoesNotHideAnotherAndDetachClearsItsCounts() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try engine(root)
    let row = try CloudReleasedProgress.Measurement(kind: .seats, here: 2, complete: true)
    await engine.bindPlacementProgress(owner: "broken", read: { throw CloudFailure.unavailable })
    await engine.bindPlacementProgress(owner: "seats", read: { [row] })
    #expect(await engine.placementProgress() == [row])
    await engine.bindPlacementProgress(owner: "seats", read: nil)
    #expect(await engine.placementProgress().isEmpty)
    await engine.stop()
  }

  @Test func detachedSuspendedOwnerCannotReturnOldMeasurements() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try engine(root)
    let row = try CloudReleasedProgress.Measurement(kind: .seats, here: 2, complete: true)
    // The owner stops while the engine is waiting for its read.
    await engine.bindPlacementProgress(owner: "seats", read: {
      await engine.bindPlacementProgress(owner: "seats", read: nil)
      return [row]
    })
    #expect(await engine.placementProgress().isEmpty)
    #expect(await engine.placementProgress().isEmpty)
    await engine.stop()
  }

  @Test func anOldOwnerCannotReplaceANewOwnerWhileItsReadIsSuspended() async throws {
    let root = scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let engine = try engine(root)
    let old = try CloudReleasedProgress.Measurement(kind: .seats, here: 2, complete: true)
    let new = try CloudReleasedProgress.Measurement(kind: .seats, here: 3, complete: true)
    // A new owner binds while the old owner's read is still out.
    await engine.bindPlacementProgress(owner: "seats", read: {
      await engine.bindPlacementProgress(owner: "seats", read: { [new] })
      return [old]
    })
    #expect(await engine.placementProgress().isEmpty)
    #expect(await engine.placementProgress() == [new])
    await engine.stop()
  }
}
