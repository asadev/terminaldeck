import Foundation
import TerminalDeckBackend
import TerminalDeckNativeCore

@MainActor
enum NativeCloudReleasedCredentials {
  /// Ordinary sign-in supplies the real browser owners even when Arrival is off. The
  /// existing keeper and compared writer still own removal; no WebKit files are copied.
  static func browserPasswords(dataRoot: URL) throws -> NativeCloudBrowserPasswordsOwners {
    let browser = try NativeCompositionRoot.shared.browserForComposition()
    guard let passwords = browser.passwords else { throw CloudFailure.unavailable }
    return NativeCloudBrowserPasswordsOwners.live(profiles: browser.profiles, passwords: passwords,
      stateRoot: NativeProjectSecretFiles.stateRoot(dataRoot),
      gate: { await NativeProjectSecretFiles.deleteRuleGate() },
      removeCompared: { try await passwords.cloudRemoveCompared($0) },
      changes: { changed in
        let task = Task {
          let stream = await passwords.arrivalChanges()
          guard !Task.isCancelled else { return }
          changed()
          for await _ in stream {
            guard !Task.isCancelled else { return }
            changed()
          }
        }
        return { task.cancel() }
      }, macName: { await NativeProjectSecretFiles.macName($0) },
      serviceClock: { await NativeProjectSecretFiles.deleteIdentity()?.at },
      now: { Int64(Date().timeIntervalSince1970 * 1000) })
  }

  static func signing(production: NativeCompositionProduction,
    requireWriter: @escaping @Sendable () throws -> Void) -> BackendProjectSecretFilesSavedDeleteOwner {
    let configuration = production.configuration
    let cipher = BackendAccountKeychainCipher(appName: configuration.appName)
    let owner = BackendCloudSigningStore(dataRoot: production.root.dataRoot,
      roots: .configured(home: configuration.homeDirectory, environment: configuration.inheritedEnvironment),
      cipher: .keychain(cipher, available: { cipher.available() }), requireWriter: requireWriter)
    return owner.deleteRuleStore(stateRoot: NativeProjectSecretFiles.stateRoot(production.root.dataRoot),
      gate: { await NativeProjectSecretFiles.deleteRuleGate() },
      macName: { await NativeProjectSecretFiles.macName($0) },
      serviceClock: { await NativeProjectSecretFiles.deleteIdentity()?.at },
      now: { Int64(Date().timeIntervalSince1970 * 1000) })
  }
}
