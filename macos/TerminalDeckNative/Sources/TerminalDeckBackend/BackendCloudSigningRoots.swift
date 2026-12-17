import Foundation
import TerminalDeckNativeCore

/// The released source reads the OS's configured search list plus the build's explicit
/// keychain, not every keychain file on disk. Each capture rechecks that same configuration.
public struct BackendCloudSigningRoots: Sendable {
  public struct Snapshot: Sendable {
    public let keychains: [String]
    public let provisioning: [URL]
    public let checkCurrent: @Sendable () throws -> Void
    public init(keychains: [String], provisioning: [URL] = [],
      checkCurrent: @escaping @Sendable () throws -> Void = {}) {
      self.keychains = keychains
      self.provisioning = provisioning
      self.checkCurrent = checkCurrent
    }
  }
  public let read: @Sendable () throws -> Snapshot
  public init(read: @escaping @Sendable () throws -> Snapshot) { self.read = read }

  public static func configured(home: URL, environment: [String: String],
    operations: any BackendNativeSigningOwner.Operations = BackendNativeSigningOwner.SecurityOperations()) -> Self {
    let explicit = environment["TD_SIGNING_KEYCHAIN"].flatMap { $0.isEmpty ? nil : $0 }
    let profiles = ["Library/MobileDevice/Provisioning Profiles", "Library/Developer/Xcode/UserData/Provisioning Profiles"]
      .map { home.appendingPathComponent($0, isDirectory: true) }
    let configured: @Sendable () throws -> [String] = {
      let paths = try operations.sourceKeychains() + (explicit.map { [$0] } ?? [])
      guard paths.allSatisfy({ $0.hasPrefix("/") && !$0.contains("\0") }) else {
        throw CloudFailure.unsafeConfiguration
      }
      return Array(Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })).sorted()
    }
    return Self {
      let paths = try configured()
      return Snapshot(keychains: paths, provisioning: profiles, checkCurrent: {
        guard try configured() == paths else { throw CloudFailure.versionChanged }
      })
    }
  }
}
