import Foundation
import TerminalDeckNativeCore

/// Only fixed plain words and a file kind may leave a secret owner. Error descriptions can contain secrets.
enum BackendCloudSecretApplyFailure {
  static func reason(_ error: any Error, record: CloudSecretRecord, stage: String) -> String {
    // fix11 C24: each kind by its own name (BackendCloudSecretsLeanCoverage.title); every source that was not AI settings
    // or key files read "saved password", so "Private AI work" failed as "Saved passwords ... (saved password, ...)".
    let named = BackendCloudSecretsLeanCoverage.title(record.sourceId)
    let title = named == record.sourceId ? "Saved passwords" : named
    let kind: String
    if record.sourceId != "ai-settings" { kind = record.sourceId == "key-files" ? "key file" : "saved item" }
    else if record.recordId.hasSuffix(".toml") { kind = "TOML settings" }
    else if record.recordId.hasSuffix(".json") { kind = "JSON settings" }
    else { kind = "settings file" }
    // fix11 C24 (review): this line reaches the Cloud page, so the cause is fixed plain words, never a code word
    // ("CloudFailure.remote", "path.unknownRoot") and never an error's own description.
    let cause: String
    if let path = error as? ArrivalPathFailure { cause = plain(path) }
    else if let field = error as? BackendArrivalAISettingsFields.Failure { cause = plain(field) }
    else if let settings = error as? BackendArrivalAISettings.Failure { cause = plain(settings) }
    else if let failure = error as? CloudFailure {
      // The same words as the code lines on the Cloud page, said inside the brackets.
      let said = BackendCloudCodeBackup.reason(failure).replacingOccurrences(of: " It is tried again by itself.", with: "")
      cause = said.hasSuffix(".") ? String(said.dropLast()) : said
    } else if error is CancellationError { cause = "it was stopped before it finished" }
    else { cause = "this Mac could not save it" }
    let owner = record.sourceId == "ai-settings" ? "AI settings" : (record.sourceId == "key-files" ? "Key files" : title)
    return owner + " " + stage + " refused (" + kind + ", " + cause + "). It is kept and tried again."
  }
  private static func plain(_ failure: ArrivalPathFailure) -> String {
    switch failure {
    case .invalidPath, .invalidField: return "a place it names could not be read"
    case .unknownRoot: return "a folder it names is not on this Mac"
    case .ambiguousRoot: return "a folder it names matches more than one folder here"
    case .unsafeParent: return "a folder it names could not be used safely"
    case .missingTool: return "a program it names is not on this Mac"
    case .unsupportedShell: return "a command in it cannot run on this Mac"
    }
  }
  private static func plain(_ failure: BackendArrivalAISettingsFields.Failure) -> String {
    switch failure {
    case .malformed, .duplicateField: return "a setting in it could not be read"
    case .incompatibleFormat: return "a setting in it is in a form this Mac does not use"
    case .invalidStamp: return "a setting in it carries a date that could not be read"
    case .missingBinding: return "a setting in it names something this Mac does not have"
    case .unsafeAuthentication: return "a sign-in setting in it could not be used safely"
    }
  }
  private static func plain(_ failure: BackendArrivalAISettings.Failure) -> String {
    switch failure {
    case .incompleteInventory, .settingsNotReady: return "the AI settings on this Mac are not ready yet"
    case .duplicateIdentity, .invalidRecord: return "it could not be matched to one place on this Mac"
    case .verificationFailed: return "it did not match when it was checked"
    case .localCopySuppressed: return "saved passwords are switched off on this Mac"
    }
  }
}
