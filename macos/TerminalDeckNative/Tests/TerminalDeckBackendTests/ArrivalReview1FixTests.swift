import Foundation
import XCTest
@testable import TerminalDeckBackend
@testable import TerminalDeckNativeCore

final class ArrivalReview1FixTests: XCTestCase, @unchecked Sendable {
  private struct Providers: BackendProviderLaunchResolver {
    let readiness: BackendLaunchReadiness = .ready
    func loginPath() async throws -> String { "/usr/bin:/bin" }
    func resolve(_ input: BackendCreateSessionInput, loginPath: String) async throws -> BackendProviderSpec {
      .init(id: "claude", command: "/bin/sh", args: ["-c", "cat >/dev/null"], resumeArgs: [])
    }
  }
  private struct Confinement: BackendConfinementLaunchResolver {
    let readiness: BackendLaunchReadiness = .ready
    func resolve(command: String, args: [String], input: BackendCreateSessionInput,
      account: BackendAccountLaunch, context: BackendLaunchContext) async throws -> BackendConfinedLaunch {
      .init(command: command, args: args)
    }
  }
  private struct Instructions: BackendInstructionLaunchResolver {
    let readiness: BackendLaunchReadiness = .ready
    func arguments(_ input: BackendCreateSessionInput, provider: BackendProviderSpec,
      context: BackendLaunchContext) async throws -> [String] { [] }
  }
  private struct ProjectTools: BackendProjectMCPSource {
    let readiness: BackendLaunchReadiness = .ready
    func resolve(cwd: String, provider: String, loginPath: String) async throws -> BackendProjectMCPDefinition? { nil }
  }

  func testServiceOffLaunchDoesNotRequireArrivalOwners() async throws {
    let runtime = try await BackendF4Runtime.wire()
    let manager = BackendPTYManager(inheritedEnvironment: ["HOME": runtime.configuration.homeDirectory.path]) { _ in }
    do {
      let ledger = try await BackendNativeLedger.activate(store: runtime.state)
      let launcher = BackendSessionLauncher(manager: manager, dependencies: try .init(providers: Providers(),
        accounts: runtime.adapter, confinement: Confinement(), instructions: Instructions(), ledger: ledger))
      let endpoint = BackendTestMCPEndpoint(readiness: .ready, description: { nil }, catalogue: { [] },
        register: { _, _ in throw BackendAccountFailure("No MCP endpoint in this fixture") }, bind: { _, _, _ in }, revoke: { _ in })
      let launch = try BackendCoordinatedSessionLaunch(launcher: launcher, providers: Providers(),
        sessionTools: try .init(endpoint: endpoint, userData: runtime.configuration.dataDirectory),
        projectTools: try .init(source: ProjectTools(), userData: runtime.configuration.dataDirectory, inheritedEnvironment: [:]),
        reach: BackendBrowserToolReachAdapter(readiness: .ready, reachesDeviceWindows: { _ in false }, hostHoldsWindows: { false }))
      // Sign-in has bound discovery, but the service says off and neither Arrival owner exists.
      await launch.bindArrivalReadiness(id: UUID(), admitted: { false }) { XCTFail("Off must not enter Arrival readiness") }
      let profiles = await runtime.profiles
      let profile = try await profiles.create(name: "Existing account", vaultManaged: false)
      var input = BackendCreateSessionInput(cwd: runtime.root.path, provider: "claude")
      input.profileId = profile.id
      let result = try await launch.create(input, context: .init(rememberTab: false))
      XCTAssertEqual(result.session.provider, "claude")
      XCTAssertTrue(manager.list().contains { $0.id == result.session.id && $0.exitCode == nil })
      // Enabled admission must still require the new owners before allocating another session.
      await launch.bindArrivalReadiness(id: UUID(), admitted: { true }) { XCTFail("Missing owners must refuse first") }
      do { _ = try await launch.create(input); XCTFail("Arrival owners are required on its active path") }
      catch { XCTAssertEqual(error as? BackendArrivalW4AI.Failure, .ownerBindingUnavailable) }
      _ = await launch.stop()
    } catch {
      manager.killAll(); _ = await manager.drain()
      await runtime.dispose(removeRoot: true)
      throw error
    }
    await runtime.dispose(removeRoot: true)
  }

  func testServiceOffConnectedAppDeletesWithAIAttributionWithoutATerminalSession() async throws {
    let fixture = CloudDeleteToolsTests(), owner = CloudDeleteToolsTests.FakeOwner()
    let target = CloudDeleteToolsTests.plan
    let context = BackendMCPCallContext(sessionID: "", machineID: "", projectRoot: nil, attended: false,
      allowedTools: BackendCloudManagerTools.pageIDs, allowedTiers: [.read, .act], cancellation: .init())
    let args = NativeRPCValue.object([CloudDeleteToolsTests.items([("Memory", "Plan")])])
    _ = try await BackendCloudDeleteDoor.delete(args, caller: .init(kind: .key, keyName: "Writer app"),
      access: fixture.access(.key), context: context,
      door: fixture.door(["memory": owner], targets: [target], gate: false))
    let deleted = await owner.deleted
    XCTAssertEqual(deleted.count, 1)
    XCTAssertEqual(deleted.first?.actor.by, .ai)
    XCTAssertNil(deleted.first?.actor.session)
    XCTAssertEqual(deleted.first?.actor.agent, "Writer app")

    // Later item 1: a folderless W8 replacement must not widen the released project grant.
    let other = CloudDeleteToolsTests.other
    let arrival = BackendCloudDeleteDoor.Target(item: other.item, projectId: "other-project")
    for targets in [[other, arrival], [arrival]] {
      do {
        _ = try await BackendCloudDeleteDoor.delete(.object([CloudDeleteToolsTests.items([("Memory", "Idea")])]),
          caller: .init(kind: .session, sessionID: fixture.context.sessionID), access: fixture.access(.session),
          context: fixture.context, door: fixture.door(["memory": owner], targets: targets, gate: true))
        XCTFail("An unresolved or ungranted project must be refused")
      } catch { XCTAssertEqual((error as? NativeRPCError)?.code, "not-granted") }
    }
    let afterRefusals = await owner.deleted
    XCTAssertEqual(afterRefusals.count, 1)
  }

  private actor Values: CloudSecretsLogicalStore {
    nonisolated let sourceId = "servers"
    nonisolated let inventoryRow = "I14"
    nonisolated let domain = CloudSecretsDomain.server
    private var rows: [String: CloudSecretRecord] = [:]
    func capture() -> [CloudSecretRecord] { Array(rows.values) }
    func validate(_ record: CloudSecretRecord) throws {
      guard record.sourceId == sourceId, record.domain == domain.rawValue else { throw CloudFailure.invalidRequest }
    }
    func merge(_ record: CloudSecretRecord) -> CloudApplyStatus {
      if rows[record.recordId] == record { return .alreadyPresent }
      rows[record.recordId] = record
      return .applied
    }
    func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) -> Bool { rows[record.recordId] == record }
  }

  func testServiceOffCredentialImportsContinueAfterKeyChangeEvenWithUnavailableOriginals() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-review1-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let client = try await CloudSecretsFixtureClient(server: CloudSecretsFixtureServer())
    try await client.coordinator.setup()
    let values = Values(), journal = CloudSecretsFixtureJournal()
    let owner = BackendProjectSecretFilesSavedDeleteOwner(store: values, stateRoot: root, gate: { true },
      name: { _ in "Fixture credential" }, remove: { _ in false })
    // Same construction as the released graph: no Arrival admission lifetime.
    let adapter = CloudSecretsLogicalAdapter(store: owner, content: client.content, policy: client.policy,
      deviceId: client.device.deviceId, keepConflicts: { try await journal.enqueue($0) },
      retainIncomingConflict: { await journal.retain($0) })
    _ = try await adapter.exportRecords()
    let cut = CloudSnapshotCut(snapshotId: UUID().uuidString.lowercased(), at: CloudSecretsFixtureServer.now, watermarks: [:])
    func apply(_ value: String) async throws -> CloudSecretRecord {
      let record = try BackendCloudSecretsRecords.record("servers", "credential", .server, ["password": value])
      let snapshot = try await adapter.snapshot(records: [record], cut: cut)
      let prepared = try await adapter.validateIncoming(snapshot.operations, files: [])
      let receipt = try await adapter.applyPrepared(prepared, origin: .init(deviceId: client.device.deviceId, sequence: .zero))
      XCTAssertEqual(receipt.results.first?.status, .applied)
      return record
    }
    _ = try await apply("FIXTURE_BEFORE")
    let originals = try await owner.arrivalKnown()
    XCTAssertTrue(originals.isEmpty, "Ordinary imports must not create Arrival originals")
    // Reproduce an already affected installation: originals left by the reviewed code, then a new key in-place.
    _ = try await owner.arrivalCapture(deviceId: client.device.deviceId, epoch: 1,
      file: PortablePath(anchor: .deck, segments: ["keys", "logical", "servers"]))
    let heldKey = try await client.local.read()
    let oldKey = try XCTUnwrap(heldKey)
    try await client.local.saveVerified(.init(subject: oldKey.subject, deviceId: oldKey.deviceId, epoch: 2,
      version: CloudSequence(2), root: Data(repeating: 0x37, count: 32), recoveryPublicKey: oldKey.recoveryPublicKey, acknowledged: true))
    _ = try await adapter.exportRecords()
    do { try await owner.arrivalReady(); XCTFail("The retired originals fixture must be unavailable") }
    catch { XCTAssertEqual(error as? CloudFailure, .unavailable) }
    _ = try await apply("FIXTURE_AFTER")
    let latest = try await apply("FIXTURE_LATER")
    let stored = await values.capture()
    XCTAssertEqual(stored, [latest])
  }
}
