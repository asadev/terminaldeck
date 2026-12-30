import Foundation

/// A retired account registration may authenticate history, never changes written after it left the account.
public struct CloudHistoricalDeviceKey: Sendable, Equatable {
  public let key: CloudPublicJWK
  public let registeredAt: Int64?
  public let stoppedAt: Int64
  public init(key: CloudPublicJWK, registeredAt: Int64? = nil, stoppedAt: Int64) {
    self.key = key; self.registeredAt = registeredAt; self.stoppedAt = stoppedAt
  }
  public func permits(_ writtenAt: Int64?) -> Bool {
    guard let writtenAt, writtenAt > 0, stoppedAt > 0, writtenAt < stoppedAt else { return false }
    if let registeredAt { return registeredAt > 0 && writtenAt >= registeredAt }
    return true
  }
}

/// Optional service read used only to recover the account's retired registrations during migration.
public protocol CloudHistoricalDevicesPort: Sendable {
  func historicalDevices() async throws -> CloudDeviceList
}
