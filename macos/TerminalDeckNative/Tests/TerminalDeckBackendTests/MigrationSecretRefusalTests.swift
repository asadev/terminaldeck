import Foundation
import CryptoKit
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

private actor MigrationSettingsOwner: CloudSecretsLogicalStore {
  nonisolated let sourceId: String
  nonisolated let inventoryRow = "I09"
  nonisolated let domain = CloudSecretsDomain.app
  enum Mode: Sendable, Equatable { case applyPath, verifyPath, verifyFalse, locked, cancelled, unknown, good }
  var mode: Mode
  var merges = 0
  var verifications = 0
  func setMode(_ value: Mode) { mode = value }
  init(_ mode: Mode, source: String = "ai-settings") { self.mode = mode; sourceId = source }
  func capture() throws -> [CloudSecretRecord] {
    if mode == .locked { throw CloudFailure.secretsLocked }
    if mode == .cancelled { throw CancellationError() }
    return []
  }
  func validate(_ record: CloudSecretRecord) {}
  func merge(_ record: CloudSecretRecord) throws -> CloudApplyStatus {
    merges += 1
    switch mode {
    case .applyPath:
      if record.recordId.hasSuffix("config.toml") { throw ArrivalPathFailure.missingTool }
      return .applied
    case .locked: throw CloudFailure.secretsLocked
    case .cancelled: throw CancellationError()
    case .unknown: throw NSError(domain: "fixture-only-private-input", code: 1, userInfo: [NSLocalizedDescriptionKey: "fixture-only-private-input"])
    default: return merges > 1 ? .alreadyPresent : .applied
    }
  }
  func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) throws -> Bool {
    verifications += 1
    switch mode {
    case .verifyPath: throw ArrivalPathFailure.unknownRoot
    case .verifyFalse: return false
    case .locked: throw CloudFailure.secretsLocked
    case .cancelled: throw CancellationError()
    default: return true
    }
  }
}

struct MigrationSecretRefusalTests {
  private func wrapper(_ mode: MigrationSettingsOwner.Mode, root: URL) async -> BackendProjectSecretFilesSavedDeleteOwner {
    let owner = BackendProjectSecretFilesSavedDeleteOwner(store: MigrationSettingsOwner(mode), stateRoot: root,
      gate: { true }, name: { _ in "AI settings" }, remove: { _ in false })
    await owner.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)),
      local: SymmetricKey(data: Data(repeating: 8, count: 32))))
    return owner
  }
  private func record() throws -> CloudSecretRecord {
    try BackendCloudSecretsRecords.record("ai-settings", "file/home/codex/system/config.toml", .app, ["fixture": "value"])
  }
  @Test func ownerApplyFailureRefusesOnlyTheRecordAndKeepsFixedCaseAndFileKind() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-refusal-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = await wrapper(.applyPath, root: root), record = try record()
    do { _ = try await owner.merge(record); Issue.record("The record should be refused") }
    catch let refusal as CloudRecordRefusal {
      #expect(refusal.reason.contains("a program it names is not on this Mac")) // fix11 C24: plain words, no code word
      #expect(refusal.reason.contains("TOML settings"))
      #expect(!refusal.reason.contains(record.recordId))
    }
    let next = try BackendCloudSecretsRecords.record("ai-settings", "file/home/claude/system/settings.json", .app, ["fixture": "next"])
    #expect(try await owner.merge(next) == .applied, "the same owner can take the next record after a refusal")
    #expect(try await owner.verify(next, outcome: .applied))
  }
  @Test(arguments: [MigrationSettingsOwner.Mode.verifyPath, .verifyFalse])
  fileprivate func ownerVerificationThrowOrFalseIsARecordRefusal(_ mode: MigrationSettingsOwner.Mode) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-verify-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = await wrapper(mode, root: root)
    do { _ = try await owner.verify(record(), outcome: .applied); Issue.record("The record should be refused") }
    catch let refusal as CloudRecordRefusal {
      #expect(refusal.reason.contains("verify"))
      #expect(refusal.reason.contains(mode == .verifyPath ? "a folder it names is not on this Mac" : "a part did not arrive intact"))
    }
  }
  @Test func lockedKeyAndCancellationStillStopApplyAndVerification() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-stop-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    for mode in [MigrationSettingsOwner.Mode.locked, .cancelled] {
      let owner = await wrapper(mode, root: root.appendingPathComponent(mode == .locked ? "locked" : "cancelled"))
      do { _ = try await owner.merge(record()); Issue.record("Apply should stop") }
      catch {
        #expect(!(error is CloudRecordRefusal))
        #expect(mode == .locked ? error as? CloudFailure == .secretsLocked : error is CancellationError)
      }
      do { _ = try await owner.verify(record(), outcome: .applied); Issue.record("Verification should stop") }
      catch {
        #expect(!(error is CloudRecordRefusal))
        #expect(mode == .locked ? error as? CloudFailure == .secretsLocked : error is CancellationError)
      }
    }
  }
  @Test func refusedSettingsReplayRunsTheRealVerifierBeforeAcknowledging() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-replay-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MigrationSettingsOwner(.verifyFalse)
    func wrapper() async -> BackendProjectSecretFilesSavedDeleteOwner {
      let owner = BackendProjectSecretFilesSavedDeleteOwner(store: store, stateRoot: root,
        gate: { true }, name: { _ in "AI settings" }, remove: { _ in false })
      await owner.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)),
        local: SymmetricKey(data: Data(repeating: 8, count: 32))))
      return owner
    }
    let first = await wrapper()
    let record = try record()
    #expect(try await first.merge(record) == .applied)
    await #expect(throws: CloudRecordRefusal.self) { _ = try await first.verify(record, outcome: .applied) }
    // Reopen the durable wrapper too: a restart must not turn the remembered record into proof.
    let owner = await wrapper()
    #expect(try await owner.merge(record) == .alreadyPresent)
    await #expect(throws: CloudRecordRefusal.self) { _ = try await owner.verify(record, outcome: .alreadyPresent) }
    #expect(await store.verifications == 2)
    await store.setMode(.good)
    #expect(try await owner.merge(record) == .alreadyPresent)
    #expect(try await owner.verify(record, outcome: .alreadyPresent))
    #expect(await store.verifications == 3)
  }
  @Test func unknownErrorDetailsNeverLeaveTheOwner() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-safe-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let owner = await wrapper(.unknown, root: root)
    do { _ = try await owner.merge(record()); Issue.record("The record should be refused") }
    catch let refusal as CloudRecordRefusal {
      #expect(refusal.reason.contains("this Mac could not save it"))
      #expect(!refusal.reason.contains("fixture-only-private-input"))
    }
    let remote = CloudFailure.remote(.init(code: "fixture-only-private-input", message: "fixture-only-private-input", retryable: false, requestId: "fixture-only-private-input"))
    #expect(CloudSecretsLog.caseName(remote) == "CloudFailure.remote")
  }
  @Test func anySecretOwnerRefusesApplyAndVerificationWithSafeKindAndRealReplayVerification() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("migration-any-owner-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    for source in ["key-files", "api-keys"] {
      let store = MigrationSettingsOwner(.unknown, source: source)
      let owner = BackendProjectSecretFilesSavedDeleteOwner(store: store, stateRoot: root.appendingPathComponent(source),
        gate: { true }, name: { _ in "Fixture" }, remove: { _ in false })
      await owner.use(keys: .init(epoch: 1, sharedKey: SymmetricKey(data: Data(repeating: 7, count: 32)),
        local: SymmetricKey(data: Data(repeating: 8, count: 32))))
      let record = try BackendCloudSecretsRecords.record(source, "fixture-record", .app, ["fixture": "value"])
      do { _ = try await owner.merge(record); Issue.record("Apply must refuse this record") }
      catch let refusal as CloudRecordRefusal {
        #expect(refusal.reason.contains(source == "key-files" ? "Key files" : "Saved passwords"))
        #expect(refusal.reason.contains("this Mac could not save it"))
        #expect(!refusal.reason.contains("fixture-only-private-input"))
      }
      await store.setMode(.verifyFalse)
      #expect(try await owner.merge(record) == .alreadyPresent)
      await #expect(throws: CloudRecordRefusal.self) { _ = try await owner.verify(record, outcome: .applied) }
      #expect(try await owner.merge(record) == .alreadyPresent)
      await #expect(throws: CloudRecordRefusal.self) { _ = try await owner.verify(record, outcome: .alreadyPresent) }
      #expect(await store.verifications == 2)
      await store.setMode(.good)
      #expect(try await owner.verify(record, outcome: .alreadyPresent))
      for mode in [MigrationSettingsOwner.Mode.locked, .cancelled] {
        await store.setMode(mode)
        do { _ = try await owner.merge(record); Issue.record("Must stop") }
        catch { #expect(mode == .locked ? error as? CloudFailure == .secretsLocked : error is CancellationError) }
        do { _ = try await owner.verify(record, outcome: .alreadyPresent); Issue.record("Must stop") }
        catch { #expect(mode == .locked ? error as? CloudFailure == .secretsLocked : error is CancellationError) }
        do { _ = try await owner.capture(); Issue.record("Capture must stop") }
        catch { #expect(mode == .locked ? error as? CloudFailure == .secretsLocked : error is CancellationError) }
      }
    }
  }

}
