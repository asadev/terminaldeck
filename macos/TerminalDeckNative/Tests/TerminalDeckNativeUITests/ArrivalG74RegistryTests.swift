import Foundation
import XCTest
@testable import TerminalDeckBackend
import TerminalDeckNativeCore

final class ArrivalG74RegistryTests: XCTestCase, @unchecked Sendable {
  private struct Fixture: Sendable {
    let registry: BackendPROJRegistry
    let owner: BackendCloudLeanProjects
    let adapter: CloudBrainRecordAdapter
    let entry: ArrivalEntry
    let account: CloudArrivalWriteLifetime
    let attachment: CloudArrivalWriteLifetime
    let file: URL
  }

  func testAttachedLeadWriterClearsOnlyDeletedAgentAndReleasesRootReservation() async throws {
    let f = try await fixture()
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment)
    let changed = try await f.registry.arrivalClearAgentLead("reviewer", entry: f.entry, lease: lease)
    XCTAssertEqual(changed, ["selected"])
    let projects = try await f.registry.cloudLeanProjects()
    XCTAssertEqual(projects.first { $0.id == "selected" }?.lead, "")
    XCTAssertEqual(projects.first { $0.id == "selected" }?.leadName, "")
    XCTAssertEqual(projects.first { $0.id == "other" }?.lead, "agent:other")
    // A second real reservation proves the writer released its durable G01 claim.
    let reservation = try await f.registry.arrivalReserveRoots(projectIds: ["selected"],
      expectedRevision: f.registry.arrivalB1RootRevision(), lifetime: f.account)
    await reservation.release()
  }

  func testAttachedLeadWriterRefusesRevokedOriginalGrantWithoutChangingRegistry() async throws {
    let f = try await fixture()
    let before = try Data(contentsOf: f.file)
    let lease = BackendArrivalW8Delete.Lease(account: f.account, attachment: f.attachment, allowed: { _ in false })
    do {
      _ = try await f.registry.arrivalClearAgentLead("reviewer", entry: f.entry, lease: lease)
      XCTFail("A revoked original grant reached the attached lead writer")
    } catch BackendArrivalW8Delete.Failure.changed { }
    XCTAssertEqual(try Data(contentsOf: f.file), before)
  }

  private func fixture() async throws -> Fixture {
    let root = Bundle(for: ArrivalG74RegistryTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("arrival-g74-registry-" + UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("projects.json")
    let registry = BackendPROJRegistry(fileURL: file)
    var selected = PROJProject(id: "selected", name: "Selected")
    selected.lead = "agent:reviewer"; selected.leadName = "Reviewer"
    var other = PROJProject(id: "other", name: "Other")
    other.lead = "agent:other"; other.leadName = "Other"
    try await registry.cloudLeanWrite(selected)
    try await registry.cloudLeanWrite(other)
    let device = "74000000-0000-4000-8000-000000000003"
    let subject = "74000000-0000-4000-8000-000000000004"
    let hash = CloudSyncBytes.hash(Data(("https://fixture.test\n" + subject).utf8))
    let account = try CloudBrainAgentsAccount(subjectHash: hash, deviceID: device)
    let accountRoot = root.appendingPathComponent("cloud/" + hash)
    let store = try CloudBrainAgentsStore(directory: accountRoot.appendingPathComponent("records"),
      account: account, clock: .service { 1000 })
    let origins = try CloudBrainRecordOrigins(cloudFolder: root.appendingPathComponent("cloud"), account: hash)
    let owner = BackendCloudLeanProjects(registry: registry, deleteStateRoot: root.appendingPathComponent("marks"))
    let adapter = try owner.adapter(store: store, account: account, origins: origins)
    owner.configureDeleteRule(gate: { true }, macNames: { _ in "Scratch Mac" }, serviceTime: { 1000 })
    let lifetime = CloudArrivalWriteLifetime(), attachment = CloudArrivalWriteLifetime()
    let fence = BackendArrivalW6Background.Fence(account: lifetime, local: attachment, current: {})
    let scope = BackendArrivalB8OwnerScope(subject: subject, device: device, epoch: 1,
      directory: accountRoot.appendingPathComponent("arrival"), fence: fence, required: { _ in true })
    try await registry.arrivalB8Bind(scope)
    _ = try await registry.arrivalB8Capture(device: device, epoch: 1, fence: fence)

    let persistence = try BackendTaskPersistence(directory: root.appendingPathComponent("tasks"), ownership: .exclusive)
    let config = try BackendTaskConfiguration(persistence: persistence,
      creatorHistoryURL: root.appendingPathComponent("actions.jsonl"), secrets: BackendConnectedTasksMemorySecrets())
    try await config.start()
    _ = try await config.saveAgent(.object([.init("id", .string("reviewer")), .init("name", .string("Reviewer")),
      .init("provider", .string("claude")), .init("instructions", .string("Synthetic reviewer."))]))
    let source = try BackendArrivalRecords.seats(owner: BackendCloudLeanAgents(config: config), store: store,
      account: account, origins: origins, keyEpoch: 1)
    var original: ArrivalEntry?
    for try await page in await source.pages(cut: .init(snapshotId: UUID().uuidString.lowercased(), at: 2000, watermarks: [:])) {
      original = original ?? page.entries.first { $0.recordId == "agent:reviewer" }
    }
    return Fixture(registry: registry, owner: owner, adapter: adapter, entry: try XCTUnwrap(original),
      account: lifetime, attachment: attachment, file: file)
  }
}
