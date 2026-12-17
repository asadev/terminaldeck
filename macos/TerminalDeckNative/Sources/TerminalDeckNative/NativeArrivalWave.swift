import Foundation
import Observation
import SwiftUI
import TerminalDeckBackend
import TerminalDeckNativeCore

/// Existing owners are handed over only after authenticated service discovery opens Arrival.
@MainActor
struct NativeArrivalWaveOwners {
  let root: BackendCompositionRoot
  let production: NativeCompositionProduction
  let browser: @MainActor @Sendable () throws -> NativeCompositionBrowser
}

struct NativeArrivalWaveContext: Sendable {
  let shared: BackendArrivalComposition.AttachmentContext
  let identity: BackendCloudAccountIdentity
  let configuration: CloudAccountConfiguration
  let dataRoot: URL
  let recordOwners: NativeCloudRecordsLive?
  let secretOwners: NativeCloudSecretsLive?
  let owners: NativeArrivalWaveOwners?
}

@MainActor
protocol NativeArrivalWaveFactory: AnyObject {
  static func make(_ context: NativeArrivalWaveContext) async throws -> BackendArrivalComposition.Attachment
}

@MainActor protocol NativeArrivalProjectsFactory: NativeArrivalWaveFactory {}
@MainActor protocol NativeArrivalCodeFactory: NativeArrivalWaveFactory {}
@MainActor protocol NativeArrivalKeysFactory: NativeArrivalWaveFactory {}
@MainActor protocol NativeArrivalAIFactory: NativeArrivalWaveFactory {}
@MainActor protocol NativeArrivalBrowserFactory: NativeArrivalWaveFactory {}
@MainActor protocol NativeArrivalBackgroundFactory: NativeArrivalWaveFactory {}
@MainActor protocol NativeArrivalProgressFactory: NativeArrivalWaveFactory {}
@MainActor protocol NativeArrivalDeleteFactory: NativeArrivalWaveFactory {}
@MainActor protocol NativeArrivalToolsFactory: NativeArrivalWaveFactory {}

/// Objective-C class registration discovers newly added source files without a central-file edit.
/// Each class has its own fixed runtime name and protocol. Missing classes mean no contribution.
@MainActor
enum NativeArrivalWave {
  static var liveOwners: (@MainActor @Sendable () -> NativeArrivalWaveOwners?)?
  static var liveLaunch: (@MainActor @Sendable () -> BackendCoordinatedSessionLaunch?)?

  static func attach(_ shared: BackendArrivalComposition.AttachmentContext,
    identity: BackendCloudAccountIdentity, configuration: CloudAccountConfiguration, dataRoot: URL,
    records: NativeCloudRecordsLive?, secrets: NativeCloudSecretsLive?) async throws {
    try await shared.check()
    let owners = liveOwners?()
    let context = NativeArrivalWaveContext(shared: shared, identity: identity, configuration: configuration,
      dataRoot: dataRoot, recordOwners: records, secretOwners: secrets, owners: owners)
    try await attach(context)
  }

  static func factories(discover: (String) -> AnyClass? = NSClassFromString) -> [any NativeArrivalWaveFactory.Type] {
    var result: [any NativeArrivalWaveFactory.Type] = []
    if let type = discover("TDArrivalW1ProjectsFactory") as? any NativeArrivalProjectsFactory.Type { result.append(type) }
    if let type = discover("TDArrivalW2CodeFactory") as? any NativeArrivalCodeFactory.Type { result.append(type) }
    if let type = discover("TDArrivalW3KeysFactory") as? any NativeArrivalKeysFactory.Type { result.append(type) }
    if let type = discover("TDArrivalW4AIFactory") as? any NativeArrivalAIFactory.Type { result.append(type) }
    if let type = discover("TDArrivalW5BrowserFactory") as? any NativeArrivalBrowserFactory.Type { result.append(type) }
    if let type = discover("TDArrivalW6BackgroundFactory") as? any NativeArrivalBackgroundFactory.Type { result.append(type) }
    if let type = discover("TDArrivalW7ProgressFactory") as? any NativeArrivalProgressFactory.Type { result.append(type) }
    if let type = discover("TDArrivalW8DeleteFactory") as? any NativeArrivalDeleteFactory.Type { result.append(type) }
    if let type = discover("TDArrivalW9ToolsFactory") as? any NativeArrivalToolsFactory.Type { result.append(type) }
    return result
  }

  static func attach(_ context: NativeArrivalWaveContext,
    factories supplied: [any NativeArrivalWaveFactory.Type]? = nil) async throws {
    for factory in supplied ?? factories() {
      try await context.shared.check()
      let attachment = try await factory.make(context)
      do {
        try await context.shared.check()
        try await context.shared.engine.attach(attachment)
      }
      catch { await attachment.stop(); throw error }
    }
  }
}

/// Existing surfaces read these hooks; absent wave pieces add no rows or controls.
@MainActor @Observable
final class NativeArrivalWavePresentation {
  static let shared = NativeArrivalWavePresentation()
  var profileProgress: @MainActor (String) -> String? = { _ in nil }
  var browserPasswords: NativeCloudBrowserPasswordsOwners?
  var signIns: @MainActor () -> [NativeArrivalStore.SignIn] = { [] }
  var contents: @MainActor (BackendCloudContents, [String: BackendCloudContentsHandle], Bool) async throws
    -> (model: BackendCloudContents, handles: [String: BackendCloudContentsHandle]) = { model, handles, _ in (model, handles) }
  var open: @MainActor (BackendCloudContents.Item, String?, Bool) async throws -> NativeCloudOpened? = { _, _, _ in nil }
  var useVersion: @MainActor (BackendCloudContents.Item, BackendCloudContents.Version, Bool) async throws -> Bool = { _, _, _ in false }
  var deleteOwners: @MainActor () async -> [String: any CloudDeleteOwning] = { [:] }
  var deleteTargets: @MainActor () async throws -> [BackendCloudDeleteDoor.Target] = { [] }
  var accountSessionRows: @MainActor ([BackendCloudSessionsRead.Row], Bool) -> [BackendCloudSessionsRead.Row] = { rows, _ in rows }
}
