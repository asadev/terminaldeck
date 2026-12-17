import Foundation
import Testing
import TerminalDeckBackend
import TerminalDeckNativeCore
@testable import TerminalDeckNative

@Suite(.serialized)
struct ArrivalJoinedWiringTests {
  private func records() -> BackendArrivalComposition.Records {
    .init(resolve: { _, _ in throw ArrivalFailure.unavailable }, current: { true },
      keyEpoch: { 1 }, disposition: { _ in .required })
  }

  private func entry() throws -> ArrivalEntry {
    let payload = CloudValue(.object([.init("row", .string("I10"))]))
    let bytes = try CloudWire.canonical(payload)
    return .init(kind: "seats", recordId: "agent:one", projectId: nil, rootId: nil,
      versionId: "11111111-1111-4111-8111-111111111111", parents: [],
      originDeviceId: "22222222-2222-4222-8222-222222222222", modifiedAt: 1,
      storageClass: .brain, keyEpoch: 1, platforms: [.macos], payloadType: "td-arrival-owned-record-1",
      payload: payload, rawBytes: try .init(Int64(bytes.count)), rawSha256: CloudSyncBytes.hash(bytes), slices: [])
  }

  @Test func damagedActualRegistryCannotBecomeAnExhaustiveEmptyCut() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent(".arrival-join4-registry-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("projects.json")
    try Data("malformed registry".utf8).write(to: file)
    let registry = BackendPROJRegistry(fileURL: file, writable: false)
    await #expect(throws: CloudFailure.unavailable) {
      _ = try await registry.arrivalW1RegisteredRoots(lifetime: CloudArrivalWriteLifetime())
    }
  }

  @Test @MainActor func actualKindSpellingsUseTheReleasedLocalChoices() {
    #expect(NativeArrivalW8DeleteFactory.choice(for: "browser-logins") == .secrets)
    #expect(NativeArrivalW8DeleteFactory.choice(for: "app-chats") == .sessions)
    let choices = TDArrivalW7ProgressFactory.choices(.init(off: [.instructionFiles, .sessions, .secrets]))
    #expect(choices.enabledKinds["ai-settings"] == false)
    #expect(choices.enabledKinds["app-chats"] == false)
    #expect(choices.enabledKinds["browser-logins"] == false)
  }

  @Test @MainActor func realKindSpellingsUseTheSameLocalChoicesInPolicyAndProgress() {
    #expect(NativeArrivalW8DeleteFactory.choice(for: "app-chats") == .sessions)
    #expect(NativeArrivalW8DeleteFactory.choice(for: "browser-logins") == .secrets)
    let choices = TDArrivalW7ProgressFactory.choices(.init(off: [.instructionFiles, .sessions, .secrets]))
    #expect(choices.enabledKinds["ai-settings"] == false)
    #expect(choices.enabledKinds["app-chats"] == false)
    #expect(choices.enabledKinds["browser-logins"] == false)
  }

  @Test @MainActor func joinedBinaryFindsAllNineFactoriesInOrder() {
    let names = NativeArrivalWave.factories().map { NSStringFromClass($0) }
    #expect(names == ["TDArrivalW1ProjectsFactory", "TDArrivalW2CodeFactory", "TDArrivalW3KeysFactory",
      "TDArrivalW4AIFactory", "TDArrivalW5BrowserFactory", "TDArrivalW6BackgroundFactory",
      "TDArrivalW7ProgressFactory", "TDArrivalW8DeleteFactory", "TDArrivalW9ToolsFactory"])
  }

  @Test func discoveryRemainsTheOnlyProjectRegistryAuthority() async throws {
    let routes = BackendArrivalComposition.Routes(records: records())
    try await routes.attach(.init(id: "w1", projectIds: { ["one", "two"] }))
    try await routes.attach(.init(id: "w6", projectIds: { ["two", "one"] }))
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) { _ = try await routes.projects() }
  }

  @Test func conflictingOrDuplicateProjectCutsCannotClaimCoverage() async throws {
    let routes = BackendArrivalComposition.Routes(records: records())
    try await routes.attach(.init(id: "w1", projectIds: { ["one"] }))
    try await routes.attach(.init(id: "w6", projectIds: { ["two"] }))
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) { _ = try await routes.projects() }
    let duplicate = BackendArrivalComposition.Routes(records: records())
    try await duplicate.attach(.init(id: "bad", projectIds: { ["one", "one"] }))
    await #expect(throws: ArrivalFailure.invalidWire) { _ = try await duplicate.projects() }
  }

  @Test func wavePolicyReachesRecordReadsAndPlacementAdmission() async throws {
    let records = records(), entry = try entry()
    let routes = BackendArrivalComposition.Routes(records: records)
    try await routes.attach(.init(id: "w8", disposition: { _ in .notOnThisDevice }))
    try await routes.start()
    #expect(try await records.disposition(entry) == .notOnThisDevice)
    #expect(try await routes.disposition(entry) == .notOnThisDevice)
    await #expect(throws: ArrivalFailure.unavailable) {
      _ = try await records.read(entry: entry, offset: .zero, maximumBytes: 1)
    }
    try await records.verifiedOrigin(.init(deviceId: entry.originDeviceId, sequence: .zero, committedAt: 1))
    await #expect(throws: ArrivalReceiveFailure.ownerBusy) { try await records.stage(entry: entry) }
    await routes.stop()
    await #expect(throws: CancellationError.self) { _ = try await records.disposition(entry) }
  }

  @Test func requiredWavePolicyKeepsTheActualRecordPolicy() async throws {
    let records = BackendArrivalComposition.Records(resolve: { _, _ in throw ArrivalFailure.unavailable },
      current: { true }, keyEpoch: { 1 }, disposition: { _ in .onlyOnThisDevice })
    let routes = BackendArrivalComposition.Routes(records: records)
    try await routes.attach(.init(id: "w8", disposition: { _ in .required }))
    try await routes.start()
    #expect(try await records.disposition(entry()) == .onlyOnThisDevice)
    await routes.stop()
  }
}
