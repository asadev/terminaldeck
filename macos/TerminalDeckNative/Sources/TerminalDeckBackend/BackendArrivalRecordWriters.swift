import Foundation
import TerminalDeckNativeCore

extension DeckMemoryStore {
  func arrivalApply(_ prepared: CloudPreparedImport, row: String, origin: CloudImportOrigin,
    lifetime: CloudArrivalWriteLifetime) throws -> CloudImportReceipt {
    try lifetime.withMutation { try cloudApply(prepared, row: row, origin: origin) }
  }
}

extension BackendCloudBrainMemory {
  func arrivalApply(_ prepared: CloudPreparedImport, origin: CloudImportOrigin,
    lifetime: CloudArrivalWriteLifetime) async throws -> CloudVerification {
    let receipt = try await store.arrivalApply(prepared, row: row, origin: origin, lifetime: lifetime)
    return try await store.cloudVerify(receipt)
  }
}

extension BackendTaskConfiguration {
  func arrivalImport(_ prepared: CloudPreparedImport, account: CloudBrainAgentsAccount,
    lifetime: CloudArrivalWriteLifetime) throws -> CloudVerification {
    try lifetime.withMutation {
      try cloudAttach(account)
      let results = try cloudAgentImport(prepared.operations)
      guard results.count == prepared.operations.count, !results.contains(where: { $0.status == .blocked }),
        try cloudAgentRetained(prepared.operations) else { throw CloudFailure.unavailable }
      return .init(verified: true, counts: .init(domains: Set(prepared.operations.map(\.domain)).count,
        records: prepared.operations.count, files: 0,
        bytes: try prepared.operations.reduce(Int64(0)) { $0 + Int64(try CloudWire.canonical($1.payload).count) }, blocked: 0), reasons: [])
    }
  }
}

extension BackendAppSettingsStore {
  func arrivalPatch(_ patch: NativeRPCValue, lifetime: CloudArrivalWriteLifetime) throws -> NativeRPCValue {
    try lifetime.withMutation { try self.patch(patch) }
  }
  func arrivalPatchProject(_ project: String, values: NativeRPCValue,
    lifetime: CloudArrivalWriteLifetime) throws -> NativeRPCValue {
    try lifetime.withMutation { try patchProject(project, values: values) }
  }
}

extension NativeStateStore {
  func arrivalPreferences(_ patch: NativeRPCValue, lifetime: CloudArrivalWriteLifetime) throws -> NativeRPCValue {
    try lifetime.withMutation { try setPreferences(patch) }
  }
}
