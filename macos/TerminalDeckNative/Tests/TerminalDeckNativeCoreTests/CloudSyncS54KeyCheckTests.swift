import Foundation
import XCTest
@testable import TerminalDeckNativeCore

/// s54 (26 Dec 2026, his Mac mini): 4,978 waiting saved passwords were read and opened at every step of a send, to find those
/// of an older key. These tests count what is read, never how long it takes.
extension CloudSyncTests {
  /// Saved passwords that wait (the service holds them back) are opened once per key, not at every step of the send; a new
  /// key looks at all of them again and takes the older ones out of the queue, as before.
  func testS54WaitingSavedPasswordsAreOpenedOncePerKey() async throws {
    let server = try CloudSyncFixtureServer(root: scratch(), device: device), protected = CloudSyncProtectedFixtureContent()
    let (client, store, _) = try await reviewProtectedClient(try scratch(), server: server, content: protected)
    await server.setFailure(.secretsLocked)
    var waiting: [String] = []
    for _ in 0..<12 {
      let one = try await reviewProtectedOperation(protected)
      waiting.append(one.opId)
      _ = try await client.enqueue([one])
    }
    for _ in 0..<4 { _ = try await client.flush() }
    var read = await client.quietReads.epoch
    XCTAssertEqual(read, 12, "four steps, twelve records: each once")
    XCTAssertEqual(try store.queuedCount(), 12, "they still wait")
    let late = try await reviewProtectedOperation(protected)
    waiting.append(late.opId)
    _ = try await client.enqueue([late])
    for _ in 0..<3 { _ = try await client.flush() }
    read = await client.quietReads.epoch
    XCTAssertEqual(read, 13, "only the new one")
    await protected.setEpoch(2) // "Start new saved passwords" on another device
    _ = try await client.flush()
    read = await client.quietReads.epoch
    XCTAssertEqual(read, 26, "a new key looks at every waiting one")
    XCTAssertEqual(Set(try store.rows("SELECT opId FROM retired_sends").map { String(decoding: $0[0], as: UTF8.self) }), Set(waiting))
    XCTAssertEqual(try store.queuedCount(), 0)
  }

  /// A look that failed is owed again, what is added during a look stays for the next one, and a record that returns to the
  /// queue is looked at whatever was looked at before.
  func testS54NothingEntersTheQueueUnlooked() throws {
    let store = try makeStore(try scratch())
    let early = try op(entity: "early"), late = try op(entity: "late")
    _ = try store.enqueue([early])
    let first = store.toCheckEpoch(3, domains: ["memory"])
    XCTAssertTrue(first.whole)
    XCTAssertEqual(try store.queuedToCheckEpoch(first).count, 1)
    XCTAssertTrue(store.toCheckEpoch(3, domains: ["memory"]).whole, "not marked as looked at: owed again")
    _ = try store.enqueue([late]) // while the look runs
    store.checkedEpoch(first)
    let second = store.toCheckEpoch(3, domains: ["memory"])
    XCTAssertFalse(second.whole)
    XCTAssertEqual(second.added, [late.opId])
    XCTAssertEqual(try store.queuedToCheckEpoch(second).count, 1)
    store.checkedEpoch(second)
    XCTAssertTrue(store.toCheckEpoch(3, domains: ["memory"]).added.isEmpty)
    store.noteToCheckEpoch(early.opId, domain: "memory") // it was parked and comes back
    store.noteToCheckEpoch("another-kind", domain: "notes")
    XCTAssertEqual(store.toCheckEpoch(3, domains: ["memory"]).added, [early.opId])
    XCTAssertTrue(store.toCheckEpoch(4, domains: ["memory"]).whole)
    XCTAssertTrue(store.toCheckEpoch(4, domains: ["memory", "notes"]).whole)
  }
}
