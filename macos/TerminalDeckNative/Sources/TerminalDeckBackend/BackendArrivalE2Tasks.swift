import Foundation
import TerminalDeckNativeCore

/// Task metadata keeps the owner's original identities. There is no fallback from a missing
/// retained link revision to today's visible task, a guessed path, or an invented empty array.
public enum BackendArrivalE2Tasks {
  /// Additional revocation only; actual owners still acquire their own writer and account leases.
  @TaskLocal public static var additionalCheck: (@Sendable () throws -> Void)?
  public static func validate(_ links: BackendArrivalRecords.TaskLinks) throws {
    guard let comments = links.comments.raw.elements else { throw CloudFailure.invalidRequest }
    var commentIds = Set<String>()
    for comment in comments {
      guard let id = comment["id"].string, commentIds.insert(id).inserted else { throw CloudFailure.invalidRequest }
      try CloudArrivalWire.stableId(id)
    }
    for references in [links.attachments, links.runHistory] {
      guard Set(references).count == references.count else { throw CloudFailure.invalidRequest }
      for id in references { try CloudArrivalWire.stableId(id) }
    }
  }

  public static func equal(_ a: BackendArrivalRecords.TaskLinks, _ b: BackendArrivalRecords.TaskLinks) throws -> Bool {
    try validate(a); try validate(b)
    return a.comments == b.comments && a.attachments == b.attachments && a.runHistory == b.runHistory
  }

  /// An additive port for the actual task-file/history owners. Checking readiness never starts
  /// a task/run. The writer must put fields and these exact links in the same owner transaction.
  public struct Links: Sendable {
    public let check: @Sendable () async throws -> Void
    public let capture: @Sendable (CloudOperation) throws -> BackendArrivalRecords.TaskLinks
    public let ready: @Sendable (String, BackendArrivalRecords.TaskLinks) async throws -> Bool
    public let readback: @Sendable (String) async throws -> BackendArrivalRecords.TaskLinks
    private var deliveryVerification: (@Sendable (String, BackendArrivalRecords.TaskLinks) async throws -> Bool)?
    public init(check: @escaping @Sendable () async throws -> Void,
      capture: @escaping @Sendable (CloudOperation) throws -> BackendArrivalRecords.TaskLinks,
      ready: @escaping @Sendable (String, BackendArrivalRecords.TaskLinks) async throws -> Bool,
      readback: @escaping @Sendable (String) async throws -> BackendArrivalRecords.TaskLinks) {
      self.check = check; self.capture = capture; self.ready = ready; self.readback = readback
      self.deliveryVerification = nil
    }
    /// Receipt-backed suppliers compare two independently opened material cuts within one call.
    /// Keeping the cut on the stack avoids sharing a last-ready cache between concurrent imports.
    public func withDeliveryVerification(
      _ verify: @escaping @Sendable (String, BackendArrivalRecords.TaskLinks) async throws -> Bool
    ) -> Links {
      var result = self
      result.deliveryVerification = verify
      return result
    }
    public func original(_ operation: CloudOperation) throws -> BackendArrivalRecords.TaskLinks {
      try Task.checkCancellation()
      let result = try capture(operation)
      try BackendArrivalE2Tasks.validate(result)
      return result
    }
    private func checked() async throws {
      try BackendArrivalE2Tasks.additionalCheck?()
      try await check()
      try BackendArrivalE2Tasks.additionalCheck?()
    }
    public func verify(_ entity: String, _ expected: BackendArrivalRecords.TaskLinks) async throws -> Bool {
      try await checked()
      try BackendArrivalE2Tasks.validate(expected)
      if let deliveryVerification {
        let verified = try await deliveryVerification(entity, expected)
        try await checked()
        return verified
      }
      guard try await ready(entity, expected) else { return false }
      try await checked()
      let actual = try await readback(entity)
      try await checked()
      return try BackendArrivalE2Tasks.equal(actual, expected)
    }
  }
}

extension BackendTaskStore {
  /// The final synchronous task writer holds revocation through the write and readback. The
  /// field-merge owner calls this entry point when Arrival installed its task-local lifetime.
  /// Ordinary legacy writes retain their existing path.
  public func arrivalE2Write(_ value: NativeRPCValue, trash: Bool,
    lifetime: CloudArrivalWriteLifetime) throws {
    try lifetime.withMutation {
      try cloudKindsWrite(value, trash: trash)
      let stored = try cloudKindsTasks().filter { $0.row["id"].string == value["id"].string }
      guard stored.count == 1, let actual = stored.first,
        actual.place == (trash ? "trash" : "tasks"), actual.row == value else {
        throw ArrivalReceiveFailure.ownerVerification
      }
    }
  }
}
