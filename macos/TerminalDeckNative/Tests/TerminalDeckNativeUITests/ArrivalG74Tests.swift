import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

/// Real writer regressions, using only isolated synthetic configuration, projects and runs.
final class ArrivalG74Tests: XCTestCase, @unchecked Sendable {
  func testLegacyRemovalClearsOnlyItsLeadAndRetiresItsWholeHistory() async throws {
    let fixture = try await makeFixture()
    try await fixture.config.removeAgent(Self.seat, deletedBy: Self.actor)
    try await assertRemoved(fixture)
  }

  func testUnfencedInstalledEffectsRefuseBeforeChangingAnyOwner() async throws {
    let fixture = try await makeFixture()
    let before = try await ownedBytes(fixture)
    do {
      try await BackendArrivalB9KeeperTransactions.$lease.withValue(.init(
        account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime())) {
        try await fixture.config.removeAgent(Self.seat, deletedBy: Self.actor)
      }
      XCTFail("A nonthrowing legacy effect was accepted as an Arrival final writer")
    } catch BackendArrivalW8Delete.Failure.missingWriterLease { }
    let after = try await ownedBytes(fixture)
    XCTAssertEqual(after, before)
    let effects = await fixture.effects.values()
    XCTAssertEqual(effects, [])
  }

  func testAccountRevocationAtActualLeadWriterKeepsLead() async throws {
    let fixture = try await makeFixture()
    let account = CloudArrivalWriteLifetime()
    account.invalidate()
    try await assertLeadRefuses(fixture, lease: .init(account: account, attachment: CloudArrivalWriteLifetime()))
  }

  func testAttachmentCancellationAtActualLeadWriterKeepsLead() async throws {
    let fixture = try await makeFixture()
    let attachment = CloudArrivalWriteLifetime()
    attachment.invalidate()
    try await assertLeadRefuses(fixture, lease: .init(account: CloudArrivalWriteLifetime(), attachment: attachment))
  }

  func testAccountRevocationAtActualHistoryWriterKeepsRunsRollupsAndRuntime() async throws {
    let fixture = try await makeFixture()
    let account = CloudArrivalWriteLifetime()
    account.invalidate()
    try await assertHistoryRefuses(fixture, lease: .init(account: account, attachment: CloudArrivalWriteLifetime()))
  }

  func testAttachmentCancellationAtActualHistoryWriterKeepsRunsRollupsAndRuntime() async throws {
    let fixture = try await makeFixture()
    let attachment = CloudArrivalWriteLifetime()
    attachment.invalidate()
    try await assertHistoryRefuses(fixture, lease: .init(account: CloudArrivalWriteLifetime(), attachment: attachment))
  }

  func testRevokedOriginalGrantAtActualLeadWriterKeepsLead() async throws {
    let fixture = try await makeFixture()
    try await assertLeadRefuses(fixture, lease: .init(account: CloudArrivalWriteLifetime(),
      attachment: CloudArrivalWriteLifetime(), allowed: { _ in false }))
  }

  func testRevokedOriginalGrantAtActualHistoryWriterKeepsWholeHistory() async throws {
    let fixture = try await makeFixture()
    try await assertHistoryRefuses(fixture, lease: .init(account: CloudArrivalWriteLifetime(),
      attachment: CloudArrivalWriteLifetime(), allowed: { _ in false }))
  }

  func testUnattachedTaskArchiveIsUnavailableRatherThanCompleteZero() async throws {
    let fixture = try await makeFixture()
    do {
      _ = try await fixture.store.arrivalHistoryInventory(keyEpoch: 1,
        authority: .init(lifetime: CloudArrivalWriteLifetime(), current: {}))
      XCTFail("Unactivated original archive was reported as complete")
    } catch CloudFailure.unavailable { }
  }

  func testVerifiedRemoteRemovalClearsOnlyItsLeadAndRetiresItsWholeHistory() async throws {
    let fixture = try await makeFixture()
    await fixture.config.setArrivalSeatEffects(registry: fixture.registry, store: fixture.store)
    let publication = try BackendArrivalW8Delete.publication(fixture.expected, scope: .everywhere, actor: Self.actor)
    let owner = BackendCloudLeanAgents(config: fixture.config)
    // Exercise the same verified receiver entry point used by the other Mac. Deliver the
    // instruction too, as independent record ordering must not change the agent effects.
    for entry in publication.entries.sorted(by: { $0.recordId < $1.recordId }) {
      _ = try await owner.arrivalW8Perform(.removeVerified(entry, try BackendArrivalW8Delete.intent(entry),
        try .init(1), 2_000), lease: .init(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime()))
    }
    try await assertRemoved(fixture, expectedEffects: [])
  }

  func testFencedLocalRemovalUsesTheSameRetainedWritersWithoutLegacyCallbacks() async throws {
    let fixture = try await makeFixture()
    await fixture.config.setArrivalSeatEffects(registry: fixture.registry, store: fixture.store)
    try await withSeatContext(.init(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime()),
      expected: fixture.expected) {
      try await fixture.config.removeAgent(Self.seat, deletedBy: Self.actor)
    }
    try await assertRemoved(fixture, expectedEffects: [])
  }

  func testHistoryWriterFailurePropagatesAndKeepsAgentAndLead() async throws {
    let fixture = try await makeFixture()
    let unstarted = BackendTaskStore(persistence: fixture.persistence)
    await fixture.config.setArrivalSeatEffects(registry: fixture.registry, store: unstarted)
    let before = try await ownedBytes(fixture)
    do {
      try await withSeatContext(.init(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime()),
        expected: fixture.expected) {
        try await fixture.config.removeAgent(Self.seat, deletedBy: Self.actor)
      }
      XCTFail("A failed real history writer was accepted as a completed agent removal")
    } catch let error as NativeRPCError { XCTAssertEqual(error.code, "not-started") }
    let after = try await ownedBytes(fixture)
    XCTAssertEqual(after, before)
  }

  private static let seat = "g74-reviewer"
  private static let actor = CloudDeleteActor(by: .ai,
    mac: "74000000-0000-4000-8000-000000000001", macName: "Scratch computer",
    session: "Scratch review", agent: "Scratch reviewer", at: 1_000,
    group: "74000000-0000-4000-8000-000000000002")

  private struct Fixture: Sendable {
    let root: URL
    let persistence: BackendTaskPersistence
    let config: BackendTaskConfiguration
    let store: BackendTaskStore
    let registry: BackendPROJRegistry
    let effects: Effects
    let expected: [ArrivalEntry]
  }

  private actor Effects {
    private var calls: [String] = []
    private var failures: [String] = []
    func called(_ value: String) { calls.append(value) }
    func failed(_ error: Error) { failures.append(String(describing: type(of: error))) }
    func values() -> [String] { calls }
    func errors() -> [String] { failures }
  }

  private func makeFixture() async throws -> Fixture {
    let root = Bundle(for: ArrivalG74Tests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g74-" + UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    let persistence = try BackendTaskPersistence(directory: root.appendingPathComponent("tasks"), ownership: .exclusive)
    let run: (String, String) -> NativeRPCValue = { id, agent in
      .object([.init("id", .string(id)), .init("agent_id", .string(agent)),
        .init("session_id", .string("scratch-session-" + id)), .init("started_at", .number(100)),
        .init("ended_at", .number(200)), .init("tokens", .number(17))])
    }
    try persistence.write("task-runs.json", value: .object([
      .init("v", .number(1)), .init("agentRuns", .array([run("seat-run", Self.seat), run("other-run", "g74-other")])),
      .init("agentRunRollups", .object([
        .init(Self.seat + ":2026-11-25", .object([.init("agent_id", .string(Self.seat)), .init("tokens", .number(31))])),
        .init("g74-other:2026-11-25", .object([.init("agent_id", .string("g74-other")), .init("tokens", .number(43))]))])),
      .init("agentRuntimeState", .object([
        .init(Self.seat, .object([.init("paused", .bool(true))])),
        .init("g74-other", .object([.init("paused", .bool(false))]))]))]))
    let store = BackendTaskStore(persistence: persistence)
    try await store.start()
    let config = try BackendTaskConfiguration(persistence: persistence,
      creatorHistoryURL: root.appendingPathComponent("creators/actions.jsonl"), secrets: BackendConnectedTasksMemorySecrets())
    try await config.start()
    _ = try await config.saveAgent(.object([.init("id", .string(Self.seat)), .init("name", .string("Scratch reviewer")),
      .init("provider", .string("claude")), .init("instructions", .string("Synthetic seat instructions."))]))
    let account = try CloudBrainAgentsAccount(subjectHash: String(repeating: "7", count: 64), deviceID: Self.actor.mac)
    let accountDirectory = try account.directory(owner: root, namespace: "records")
    let mergeStore = try CloudBrainAgentsStore(directory: accountDirectory, account: account, clock: .init(read: { 1_000 }))
    let origins = try CloudBrainRecordOrigins(cloudFolder: accountDirectory, account: account.subjectHash, fileName: "origins.json")
    let source = try BackendArrivalRecords.seats(owner: BackendCloudLeanAgents(config: config), store: mergeStore,
      account: account, origins: origins, keyEpoch: 1)
    var expected: [ArrivalEntry] = []
    for try await page in await source.pages(cut: .init(snapshotId: UUID().uuidString.lowercased(), at: 2_000, watermarks: [:])) {
      expected += page.entries.filter { $0.recordId == "agent:" + Self.seat || $0.recordId == "instruction:" + Self.seat + ".md" }
    }
    guard Set(expected.map(\.recordId)) == ["agent:" + Self.seat, "instruction:" + Self.seat + ".md"] else {
      throw CloudFailure.unavailable
    }
    try config.recordDeletes.arrivalRemember(expected,
      lease: .init(account: CloudArrivalWriteLifetime(), attachment: CloudArrivalWriteLifetime()))
    let registry = BackendPROJRegistry(fileURL: root.appendingPathComponent("projects.registry.json"))
    var removed = PROJProject(id: "g74-project", name: "Scratch project")
    removed.lead = "agent:" + Self.seat
    removed.leadName = "Scratch reviewer"
    var other = PROJProject(id: "g74-other-project", name: "Other scratch project")
    other.lead = "agent:g74-other"
    other.leadName = "Other scratch reviewer"
    // The real inert writer avoids a fixture setup sweep or any installed global registry.
    try await registry.cloudLeanWrite(removed)
    try await registry.cloudLeanWrite(other)
    let effects = Effects()
    await config.setHistoryRetirement { id in
      await Task.yield()
      do {
        try await store.retireAgentHistory(id)
        await effects.called("history:" + id)
      } catch { await effects.failed(error) }
    }
    await config.setAgentRemoved { id in
      await Task.yield()
      do {
        _ = try await registry.clearLeads { $0 == id }
        await effects.called("lead:" + id)
      } catch { await effects.failed(error) }
    }
    return .init(root: root, persistence: persistence, config: config, store: store, registry: registry, effects: effects, expected: expected)
  }

  private func assertRemoved(_ fixture: Fixture, expectedEffects: [String] = ["history:" + ArrivalG74Tests.seat, "lead:" + ArrivalG74Tests.seat]) async throws {
    let remaining = try await fixture.config.agent(Self.seat)
    XCTAssertNil(remaining)
    let projects = try await fixture.registry.cloudLeanProjects()
    XCTAssertEqual(projects.first { $0.id == "g74-project" }?.lead, "")
    XCTAssertEqual(projects.first { $0.id == "g74-other-project" }?.lead, "agent:g74-other")
    let history = try XCTUnwrap(fixture.persistence.read("task-runs.json"))
    let retired = try XCTUnwrap(history["agentRuns"].elements?.first { $0["id"].string == "seat-run" }?["agent_id"].string)
    XCTAssertTrue(retired.hasPrefix(Self.seat + "~retired-"))
    XCTAssertEqual(history["agentRuns"].elements?.first { $0["id"].string == "other-run" }?["agent_id"].string, "g74-other")
    XCTAssertEqual(history["agentRunRollups"][retired + ":2026-11-25"]["tokens"].number, 31)
    XCTAssertEqual(history["agentRunRollups"]["g74-other:2026-11-25"]["tokens"].number, 43)
    XCTAssertTrue(history["agentRuntimeState"][Self.seat].isNullish)
    XCTAssertEqual(history["agentRuntimeState"]["g74-other"]["paused"].bool, false)
    let calls = await fixture.effects.values()
    let errors = await fixture.effects.errors()
    XCTAssertEqual(calls, expectedEffects)
    XCTAssertEqual(errors, [])
    let reopened = BackendTaskStore(persistence: fixture.persistence)
    try await reopened.start()
    let run = try await reopened.agentRun("seat-run")
    XCTAssertEqual(run?["agent_id"].string, retired)
  }

  private func ownedBytes(_ fixture: Fixture) async throws -> [Data?] {
    let instructions = try BackendTaskPersistence(directory: fixture.persistence.directory.appendingPathComponent("agent-instructions"))
    return try [fixture.persistence.readOwnedBytes("task-config.json"), fixture.persistence.readOwnedBytes("task-runs.json"),
      Data(contentsOf: fixture.root.appendingPathComponent("projects.registry.json")), instructions.readOwnedBytes(Self.seat + ".md")]
  }

  private func withSeatContext(_ lease: BackendArrivalW8Delete.Lease, expected: [ArrivalEntry],
    operation: () async throws -> Void) async throws {
    try await BackendArrivalB9KeeperTransactions.$lease.withValue(lease) {
      try await BackendArrivalB9KeeperTransactions.$expected.withValue(expected, operation: operation)
    }
  }

  private func assertLeadRefuses(_ fixture: Fixture, lease: BackendArrivalW8Delete.Lease) async throws {
    let before = try Data(contentsOf: fixture.root.appendingPathComponent("projects.registry.json"))
    do {
      try await withSeatContext(lease, expected: fixture.expected) {
        await Task.yield()
        _ = try await fixture.registry.clearLeads { $0 == Self.seat }
      }
      XCTFail("The real lead writer ignored revoked Arrival authority")
    } catch is CancellationError { }
    catch BackendArrivalW8Delete.Failure.changed { }
    let after = try Data(contentsOf: fixture.root.appendingPathComponent("projects.registry.json"))
    XCTAssertEqual(after, before)
  }

  private func assertHistoryRefuses(_ fixture: Fixture, lease: BackendArrivalW8Delete.Lease) async throws {
    let before = try fixture.persistence.readOwnedBytes("task-runs.json")
    do {
      try await withSeatContext(lease, expected: fixture.expected) {
        await Task.yield()
        try await fixture.store.retireAgentHistory(Self.seat)
      }
      XCTFail("The real history writer ignored revoked Arrival authority")
    } catch is CancellationError { }
    catch BackendArrivalW8Delete.Failure.changed { }
    let after = try fixture.persistence.readOwnedBytes("task-runs.json")
    XCTAssertEqual(after, before)
  }
}
