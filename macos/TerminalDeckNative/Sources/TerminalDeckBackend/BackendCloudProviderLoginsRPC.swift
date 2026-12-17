import Foundation
import TerminalDeckNativeCore

/// Internal operation on the existing authenticated account facade. It is deliberately
/// absent from page/channel registration and MCP; only native Cloud assembly calls it.
public enum BackendCloudProviderLoginsRPC {
  public static let channel = "host.cloud.logins"
  public static func perform(owner: BackendCloudProviderLogins, arguments: [NativeRPCValue],
    context: NativeRPCContext) async throws -> NativeRPCValue {
    guard context.caller == .nativeApp, context.origin == nil,
      let operation = arguments.first?.string else { throw CloudFailure.gateClosed }
    func record() throws -> CloudSecretRecord {
      guard arguments.count >= 2 else { throw CloudFailure.invalidRequest }
      return try CloudWire.decode(CloudSecretRecord.self, from: arguments[1].encodedJSON(), maximumBytes: CloudWire.maximumRecordPayloadBytes)
    }
    switch operation {
    case "capture":
      guard arguments.count == 1 else { throw CloudFailure.invalidRequest }
      return try NativeRPCValue.parseJSON(JSONEncoder().encode(await owner.capture()), maximumBytes: 2 * 1024 * 1024)
    case "merge":
      guard arguments.count == 2 else { throw CloudFailure.invalidRequest }
      return .string(try await owner.merge(record()).rawValue)
    case "verify":
      guard arguments.count == 3, let status = CloudApplyStatus(rawValue: arguments[2].string ?? "") else { throw CloudFailure.invalidRequest }
      return .bool(try await owner.verify(record(), outcome: status))
    case "missing":
      guard arguments.count == 2 else { throw CloudFailure.invalidRequest }
      return .bool(try await owner.locallyMissing(record()))
    case "remove":
      guard arguments.count == 2 else { throw CloudFailure.invalidRequest }
      return .bool(try await owner.remove(record()))
    case "path":
      guard arguments.count == 2, let id = arguments[1].string else { throw CloudFailure.invalidRequest }
      return try await owner.credentialPath(id).map(NativeRPCValue.string) ?? .null
    default: throw CloudFailure.invalidRequest
    }
  }
}
