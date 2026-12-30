import Foundation
import Testing
@testable import TerminalDeckNativeCore
@testable import TerminalDeckBackend

private actor MigrationValidationOwner: CloudSecretsLogicalStore {
  nonisolated let sourceId = "ai-settings"
  nonisolated let inventoryRow = "I09"
  nonisolated let domain = CloudSecretsDomain.app
  enum Mode: CaseIterable, Sendable { case path, field, settings, unknown, remote, locked, cancelled }
  let mode: Mode
  init(_ mode: Mode) { self.mode = mode }
  func capture() -> [CloudSecretRecord] { [] }
  func merge(_ record: CloudSecretRecord) -> CloudApplyStatus { .alreadyPresent }
  func verify(_ record: CloudSecretRecord, outcome: CloudApplyStatus) -> Bool { true }
  func validate(_ record: CloudSecretRecord) throws {
    switch mode {
    case .path: throw ArrivalPathFailure.unsafeParent
    case .field: throw BackendArrivalAISettingsFields.Failure.unsafeAuthentication
    case .settings: throw BackendArrivalAISettings.Failure.invalidRecord
    case .unknown: throw NSError(domain: "fixture-private-text", code: 1, userInfo: [NSLocalizedDescriptionKey: "fixture-private-text"])
    case .remote: throw CloudFailure.remote(.init(code: "fixture-private-text", message: "fixture-private-text", retryable: false, requestId: "fixture-private-text"))
    case .locked: throw CloudFailure.secretsLocked
    case .cancelled: throw CancellationError()
    }
  }
}

struct MigrationValidationDiagnosticTests {
  @Test(arguments: MigrationValidationOwner.Mode.allCases)
  fileprivate func checksKeepTheirSafeCauseWhileLockedKeysAndCancellationStillStop(_ mode: MigrationValidationOwner.Mode) async throws {
    let f = try CloudBootFilesFixture(); defer { f.close() }
    let owner = BackendProjectSecretFilesSavedDeleteOwner(store: MigrationValidationOwner(mode), stateRoot: f.url("state"),
      gate: { true }, name: { _ in "Settings" }, remove: { _ in false })
    let record = CloudSecretRecord(sourceId: "ai-settings", recordId: "private-name/config.toml", domain: "app", payload: .init(.null))
    do { try await owner.validate(record); Issue.record("Expected refusal") }
    catch let refusal as CloudRecordRefusal {
      #expect(mode != .locked && mode != .cancelled)
      #expect(refusal.reason.contains("check refused (TOML settings,"))
      #expect(!refusal.reason.contains("private-name") && !refusal.reason.contains("fixture-private-text"))
      switch mode {
      // fix11 C24: the cause is plain words (this line reaches the Cloud page), never a code word.
      case .path: #expect(refusal.reason.contains("a folder it names could not be used safely"))
      case .field: #expect(refusal.reason.contains("a sign-in setting in it could not be used safely"))
      case .settings: #expect(refusal.reason.contains("it could not be matched to one place on this Mac"))
      case .remote: #expect(refusal.reason.contains("your Cloud did not accept it this time"))
      case .unknown: #expect(refusal.reason.contains("this Mac could not save it"))
      default: break
      }
    } catch {
      #expect(mode == .locked ? error as? CloudFailure == .secretsLocked : mode == .cancelled && error is CancellationError)
    }
  }
}
