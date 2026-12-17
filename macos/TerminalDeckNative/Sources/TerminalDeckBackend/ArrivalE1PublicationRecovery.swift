import Foundation
import TerminalDeckNativeCore

public enum ArrivalE1PublicationResolution: Sendable {
  case committed(ArrivalIndexPublished)
  case uncommitted
  case superseded
}

/// A POST replay is session-bound at the service. Resolve its original signed generation using
/// the new authenticated session, without decrypting content or trusting an old source journal.
public enum ArrivalE1PublicationRecovery {
  public struct Ports: Sendable {
    public let check: @Sendable () async throws -> Void
    public let read: @Sendable (ArrivalCounter?) async throws -> ArrivalIndexAnswer?
    public let changes: @Sendable (ArrivalCounter) async throws -> ArrivalChangesAnswer
    public init(check: @escaping @Sendable () async throws -> Void,
      read: @escaping @Sendable (ArrivalCounter?) async throws -> ArrivalIndexAnswer?,
      changes: @escaping @Sendable (ArrivalCounter) async throws -> ArrivalChangesAnswer) {
      self.check = check; self.read = read; self.changes = changes
    }
  }
  private static func request(_ answer: ArrivalIndexAnswer, subject: String) throws -> ArrivalPublishIndexRequest {
    guard answer.v == 2, answer.generation.value > 0, let author = answer.publisherSignPublicJwk,
      let committedAt = answer.committedAt, committedAt >= 0 else { throw ArrivalFailure.invalidSignature }
    try CloudArrivalWire.uuid(answer.createdBy)
    try CloudArrivalWire.uuid(answer.requestId)
    try answer.inventory.validate()
    let request = ArrivalPublishIndexRequest(requestId: answer.requestId, scope: "account", projectId: nil,
      parentGeneration: try .init(answer.generation.value - 1), descriptorHash: answer.descriptorHash,
      indexBundleIds: answer.indexBundleIds, inventory: answer.inventory, signature: answer.signature,
      members: answer.members, deleteIntent: answer.deleteIntent)
    try CloudSecretsCrypto.verify(answer.signature, bytes: CloudArrivalWire.indexSignatureMessage(subject: subject, request: request), key: author)
    return request
  }
  public static func resolve(_ pending: BackendArrivalCatalogPublisher.Pending, subject: String, deviceId: String,
    ports: Ports) async throws -> ArrivalE1PublicationResolution {
    guard pending.subject == subject, pending.request.scope == "account", pending.request.projectId == nil,
      pending.request.parentGeneration.value < Int64.max else { throw ArrivalFailure.identityMismatch }
    try await ports.check()
    let target = try ArrivalCounter(pending.request.parentGeneration.value + 1)
    if let answer = try await ports.read(target) {
      try await ports.check()
      guard answer.generation == target else { throw ArrivalFailure.checksumMismatch }
      let original = try request(answer, subject: subject)
      if original.requestId != pending.request.requestId { return .superseded }
      guard original == pending.request, answer.createdBy == deviceId else { throw ArrivalFailure.checksumMismatch }
      // Index GET intentionally does not invent a feed sequence. Recover the actual one from
      // the authenticated sparse feed; absence/expiry retains the pending journal for retry.
      var cursor = ArrivalCounter.zero
      while true {
        try await ports.check()
        let page = try await ports.changes(cursor)
        try await ports.check()
        guard page.v == 2, page.next >= cursor, page.head >= page.next else { throw ArrivalFailure.invalidWire }
        for event in page.events where event.type == "index" && event.id == original.requestId {
          guard event.sequence > cursor, event.sequence <= page.next, event.sequence.value > 0,
            event.generation == target, event.descriptorHash == original.descriptorHash,
            let committedAt = answer.committedAt else { throw ArrivalFailure.checksumMismatch }
          return .committed(.init(requestId: original.requestId, generation: target,
            parentGeneration: original.parentGeneration, descriptorHash: original.descriptorHash,
            inventory: original.inventory, sequence: event.sequence, committedAt: committedAt))
        }
        guard page.more else { throw ArrivalReceiveFailure.unknownIndex }
        guard page.next > cursor else { throw ArrivalFailure.invalidWire }
        cursor = page.next
      }
    }
    try await ports.check()
    let head = try await ports.read(nil)
    try await ports.check()
    if let head {
      _ = try request(head, subject: subject)
      guard head.generation == pending.request.parentGeneration else {
        // A retired/expired target is not evidence that an old delete never committed.
        throw ArrivalReceiveFailure.unknownIndex
      }
    } else {
      guard pending.request.parentGeneration == .zero else { throw ArrivalReceiveFailure.unknownIndex }
    }
    return .uncommitted
  }
  public static func resign(_ request: ArrivalPublishIndexRequest, subject: String, sign: CloudSyncSigner) async throws -> ArrivalPublishIndexRequest {
    let draft = ArrivalPublishIndexRequest(requestId: UUID().uuidString.lowercased(), scope: request.scope, projectId: request.projectId,
      parentGeneration: request.parentGeneration, descriptorHash: request.descriptorHash, indexBundleIds: request.indexBundleIds,
      inventory: request.inventory, signature: "", members: request.members, deleteIntent: request.deleteIntent)
    let signature = try await sign(CloudArrivalWire.indexSignatureMessage(subject: subject, request: draft))
    return .init(requestId: draft.requestId, scope: draft.scope, projectId: draft.projectId,
      parentGeneration: draft.parentGeneration, descriptorHash: draft.descriptorHash, indexBundleIds: draft.indexBundleIds,
      inventory: draft.inventory, signature: signature, members: draft.members, deleteIntent: draft.deleteIntent)
  }
  public static func validate(_ result: ArrivalIndexPublished, request: ArrivalPublishIndexRequest) throws {
    guard result.v == 2, result.requestId == request.requestId, result.parentGeneration == request.parentGeneration,
      request.parentGeneration.value < Int64.max, result.generation.value == request.parentGeneration.value + 1,
      result.descriptorHash == request.descriptorHash, result.inventory == request.inventory,
      result.sequence.value > 0, result.committedAt >= 0 else { throw ArrivalFailure.checksumMismatch }
  }
}
